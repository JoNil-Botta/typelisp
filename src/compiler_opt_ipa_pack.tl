;; compiler_opt_ipa_pack.tl - IPA Invariant-Arg Context Packing pass.
;;
;; Eliminates repeated >6-arg stack-argument re-staging on non-exported,
;; Ordinary-ABI callees across both:
;;   (a) Loop-invariant direct call sites: pack >=3 loop-invariant scalar /
;;       borrowed fat-ref arg words into a caller entry-block stack buffer
;;       `ctx: (& (Array u64 N))`, store once in the outermost admitting loop's
;;       verified single dominating preheader (or entry block when entry-
;;       invariant), and redirect matching in-loop calls to `F__ipa_pack`.
;;   (b) Self-recursive and mutually-recursive SCCs: find the maximal aligned
;;       tuple of >=3 packable words forwarded unchanged along every intra-SCC
;;       `Call`/`TailCall` edge, clone each member `F` into `F__ipa_pack(ctx,
;;       varying...)` forwarding `ctx` unchanged (no local `Alloc`, preserving
;;       `compiler-ir-blocks-expose-frame-at?` / tail-call safety), and turn
;;       original `F` into a thin entry wrapper (`Alloc`+`AddrOf`+`StorePtr`+
;;       `Call F__ipa_pack`+`Return`, never `TailCall`).
;;
;; Unpack placement inside `F__ipa_pack` puts each packed param's `Gep`+`Load`
;; at the nearest common dominator (NCD) of its effective uses, lifted outside
;; any enclosing loop, and projects word-only fat-ref params directly to their
;; live scalar words (skipping dead words and `Pack`).
(import compiler_ast_types as ast)
(import compiler_ir_types as ir)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as ipa_i64_map)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat)
(import stdlib.string)

;; ---------------------------------------------------------------------------
;; Constants and small helpers
;; ---------------------------------------------------------------------------
(define ipa-pack-min-gp-words : i64
  7)
(define ipa-pack-min-packed-words : i64
  3)

;; When a non-SCC call sits directly in an outer loop that contains a nested
;; inner loop, holding a loop-carried `ctx` pointer live across the outer loop
;; steals a callee-saved GP register from the hotter inner loop. Require large
;; packed-word savings before hoisting `ctx` across such an outer loop.
(define ipa-pack-outer-loop-min-words : i64
  16)
(define ipa-pack-max-params : i64
  62)
(define ipa-pack-max-slots : i64
  64)
(define ipa-pack-kind-none : i64
  0)
(define ipa-pack-kind-scc : i64
  1)
(define ipa-pack-kind-loop : i64
  2)

(define (ipa-mask-bit [p : i64]) : i64
  (shl 1 p))

(define (ipa-mask-has? [mask : i64] [p : i64]) : bool
  (!= (bit-and mask (shl 1 p)) 0))

;; Packable kind for one parameter type:
;;   0 = not packable (owned handles, inline aggregates, unit/never/etc.)
;;   1 = 1-word copy/borrowed scalar, float, raw ptr, fn ptr, or thin &/&mut
;;   2 = 2-word borrowed fat ref (&/&mut Slice/Str/Bytes)
(define (ipa-pack-param-kind [type-segment-bases : i64] [ty : (& ast.AstType)]) : i64
  (match ty
    [(or (I64) (U64) (I32) (U32) (I16) (U16) (I8) (U8) (Bool) (Char) (F64) (F32)
         (Ptr _) (MutPtr _) (Func _ _) (CFunc _ _))
      1]
    [(or (Ref _ inner) (MutRef _ inner))
      (if (ast.ast-type-segment-bases-fat-referent? type-segment-bases inner)
        2
        1)]
    [(Region _ inner)
      (ipa-pack-param-kind
        type-segment-bases
        (& (ast.ast-type-segment-bases-get type-segment-bases inner)))]
    [_ 0]))

;; GP argument words consumed by one parameter (used for the >6 GP-word gate).
;; Floats live in XMM registers on SysV and contribute 0 here.
(define (ipa-pack-param-gp-words
  [type-segment-bases : i64]
  [ty : (& ast.AstType)]) : i64
  (match ty
    [(or (I64) (U64) (I32) (U32) (I16) (U16) (I8) (U8) (Bool) (Char) (Ptr _)
         (MutPtr _) (Func _ _) (CFunc _ _) (Box _) (DynArray _) (Str) (Bytes))
      1]
    [(String) 2]
    [(or (Ref _ inner) (MutRef _ inner))
      (if (ast.ast-type-segment-bases-fat-referent? type-segment-bases inner)
        2
        1)]
    [(Region _ inner)
      (ipa-pack-param-gp-words
        type-segment-bases
        (& (ast.ast-type-segment-bases-get type-segment-bases inner)))]
    [_ 0]))

(define (ipa-pack-function-gp-words
  [type-segment-bases : i64]
  [params : (& ir.CompilerIrParamSeq)]) : i64
  (let
    [total : i64 0]
    (for [p (iterator.range 0 params.len)]
      (match (ir.compiler-ir-param-seq-borrow params p)
        [(Param _ ty _)
          (+= total (ipa-pack-param-gp-words type-segment-bases ty))]))
    total))

(define (ipa-pack-mask-words
  [type-segment-bases : i64]
  [params : (& ir.CompilerIrParamSeq)]
  [mask : i64]) : i64
  (let
    [total : i64 0]
    (for [p (iterator.range 0 params.len)]
      (when
        (ipa-mask-has? mask p)
        (match (ir.compiler-ir-param-seq-borrow params p)
          [(Param _ ty _)
            (+= total (ipa-pack-param-kind type-segment-bases ty))])))
    total))

(define (ipa-pack-mask-gp-words
  [type-segment-bases : i64]
  [params : (& ir.CompilerIrParamSeq)]
  [mask : i64]) : i64
  (let
    [total : i64 0]
    (for [p (iterator.range 0 params.len)]
      (when
        (ipa-mask-has? mask p)
        (match (ir.compiler-ir-param-seq-borrow params p)
          [(Param _ ty _)
            (+= total (ipa-pack-param-gp-words type-segment-bases ty))])))
    total))

(define (ipa-pack-param-var [params : (& ir.CompilerIrParamSeq)] [p : i64]) : i64
  (match (ir.compiler-ir-param-seq-borrow params p)
    [(Param _ _ v) v]))

(define (ipa-pack-call-args-non-sret? [args : (& ir.CompilerIrCallArgs)]) : bool
  (match args
    [(Sret _ _) false]
    [_ true]))

(define (ipa-pack-call-arg-borrow
  [args : (& args ir.CompilerIrCallArgs)]
  [index : i64]) : (& args ir.CompilerIrValue)
  (match args
    [(One a) a]
    [(Two pair)
      (if (= index 0)
        (& pair.first)
        (& pair.second))]
    [(Array values) (& (array-ref values index))]
    [(Sret values _) (& (array-ref values index))]
    [(Nil) (io.panic "ipa-pack: call arg index on empty call args")]))

(define (ipa-pack-const-value? [val : (& ir.CompilerIrValue)]) : bool
  (match val
    [(or (I64 _) (F64 _) (Bool _) (Char _) (GlobalAddr _) (Function _)) true]
    [_ false]))

(define (ipa-pack-value-eq?
  [a : (& ir.CompilerIrValue)]
  [b : (& ir.CompilerIrValue)]) : bool
  (match a
    [(Var va)
      (match b
        [(Var vb) (= va vb)]
        [_ false])]
    [(I64 xa)
      (match b
        [(I64 xb) (= xa xb)]
        [_ false])]
    [(F64 fa)
      (match b
        [(F64 fb) (= fa fb)]
        [_ false])]
    [(Bool ba)
      (match b
        [(Bool bb) (= ba bb)]
        [_ false])]
    [(Char ca)
      (match b
        [(Char cb) (= ca cb)]
        [_ false])]
    [(GlobalAddr ga)
      (match b
        [(GlobalAddr gb) (ir.compiler-ir-symbol-eq? ga gb)]
        [_ false])]
    [(Function fa)
      (match b
        [(Function fb) (ir.compiler-ir-symbol-eq? fa fb)]
        [_ false])]
    [_ false]))

;; Compute bitmask of packable params in `func`: kind in {1, 2}, param var not
;; addr-taken, not redefined by any instruction, and distinct param var IDs.
(define (ipa-pack-compute-packable-mask
  [type-segment-bases : i64]
  [params : (& params ir.CompilerIrParamSeq)]
  [vars : i64]
  [blocks : (& blocks ir.CompilerIrBlockList)]) : i64
  (when (or (<= params.len 0) (> params.len ipa-pack-max-params)) (return 0))
  (let
    [mask : i64 0]
    [var-to-param : (__tl_dyn-array i64) (__tl_make-array i64 (+ vars 1))]
    (for [i (iterator.range 0 (+ vars 1))]
      (set! (array-ref var-to-param i) -1))
    (for [p (iterator.range 0 params.len)]
      (match (ir.compiler-ir-param-seq-borrow params p)
        [(Param _ ty v)
          (when
            (and
              (>= v 0)
              (< v vars)
              (> (ipa-pack-param-kind type-segment-bases ty) 0))
            (if (>= (array-ref var-to-param v) 0)
              (set!
                mask
                (bit-and
                  mask
                  (bit-not (ipa-mask-bit (array-ref var-to-param v)))))
              (begin
                (set! (array-ref var-to-param v) p)
                (set! mask (bit-or mask (ipa-mask-bit p))))))]))
    (when (= mask 0) (return 0))
    (match blocks
      [(Array seq)
        (for [b (iterator.range 0 seq.len)]
          (match (ir.compiler-ir-block-seq-borrow seq b)
            [(Block _ instrs)
              (for [i (iterator.range 0 instrs.len)]
                (let
                  [instr (ir.compiler-ir-instr-seq-borrow instrs i)]
                  [dst : i64 (ir.compiler-ir-instr-dst instr)]
                  (when
                    (and (>= dst 0) (< dst vars))
                    (let
                      [p : i64 (array-ref var-to-param dst)]
                      (when
                        (>= p 0)
                        (set! mask (bit-and mask (bit-not (ipa-mask-bit p)))))))
                  (match instr
                    [(AddrOf _ src _)
                      (when
                        (and (>= src 0) (< src vars))
                        (let
                          [p : i64 (array-ref var-to-param src)]
                          (when
                            (>= p 0)
                            (set!
                              mask
                              (bit-and mask (bit-not (ipa-mask-bit p)))))))]
                    [_ unit])))]))])
    mask))

;; ---------------------------------------------------------------------------
;; Lightweight CFG, Cooper-Harvey-Kennedy Dominators, and Natural Loops
;; ---------------------------------------------------------------------------
(defstruct IpaCfg
  (bcount i64)
  (label-to-idx ipa_i64_map.Map)
  (succ-off (__tl_dyn-array i64))
  (succ-dst (__tl_dyn-array i64))
  (pred-off (__tl_dyn-array i64))
  (pred-src (__tl_dyn-array i64))
  (rpo (__tl_dyn-array i64))
  (rpo-len i64)
  (rpo-pos (__tl_dyn-array i64))
  (idom (__tl_dyn-array i64)))

(defstruct IpaI64Buf
  (slots (__tl_dyn-array i64))
  (len i64))

(define (ipa-i64-buf-push! [buf : (&mut IpaI64Buf)] [val : i64]) : unit
  (when
    (>= buf.len (array-length buf.slots))
    (let
      [cap : i64
        (if (= (array-length buf.slots) 0)
          16
          (* (array-length buf.slots) 2))]
      [grown : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
      (for [k (iterator.range 0 buf.len)]
        (set! (array-ref grown k) (array-ref buf.slots k)))
      (set! buf.slots grown)))
  (set! (array-ref buf.slots buf.len) val)
  (+= buf.len 1))

(define (ipa-cfg-add-succ!
  [label-to-idx : (& ipa_i64_map.Map)]
  [seen : (&mut (__tl_dyn-array i64))]
  [stamp : i64]
  [edges : (&mut IpaI64Buf)]
  [target-lbl : i64]) : unit
  (let
    [tid : i64 (ipa_i64_map.get-value-or label-to-idx target-lbl -1)]
    (when
      (and (>= tid 0) (!= (array-ref seen tid) stamp))
      (set! (array-ref seen tid) stamp)
      (ipa-i64-buf-push! edges tid))))

(define (ipa-cfg-intersect
  [idom : (& (__tl_dyn-array i64))]
  [rpo-pos : (& (__tl_dyn-array i64))]
  [b1 : i64]
  [b2 : i64]) : i64
  (let
    [f1 : i64 b1]
    [f2 : i64 b2]
    (while (!= f1 f2)
      (while (> (array-ref rpo-pos f1) (array-ref rpo-pos f2))
        (set! f1 (array-ref idom f1)))
      (while (> (array-ref rpo-pos f2) (array-ref rpo-pos f1))
        (set! f2 (array-ref idom f2))))
    f1))

(define (ipa-cfg-dominates?
  [idom : (& (__tl_dyn-array i64))]
  [rpo-pos : (& (__tl_dyn-array i64))]
  [a : i64]
  [b : i64]) : bool
  (when
    (or (< a 0) (< b 0) (< (array-ref rpo-pos a) 0) (< (array-ref rpo-pos b) 0))
    (return false))
  (let
    [cur : i64 b]
    [pos-a : i64 (array-ref rpo-pos a)]
    (while (> (array-ref rpo-pos cur) pos-a)
      (let
        [next : i64 (array-ref idom cur)]
        (when (or (< next 0) (= next cur)) (return (= cur a)))
        (set! cur next)))
    (= cur a)))

(define (ipa-cfg-build [blocks : (& blocks ir.CompilerIrBlockList)]) : IpaCfg
  (match blocks
    [(Array seq)
      (let
        [bcount : i64 seq.len]
        [label-to-idx : ipa_i64_map.Map
          (ipa_i64_map.with-capacity (+ (* bcount 2) 1))]
        [succ-off : (__tl_dyn-array i64) (__tl_make-array i64 (+ bcount 1))]
        [succ-buf : IpaI64Buf
          (IpaI64Buf (__tl_make-array i64 (+ (* bcount 2) 4)) 0)]
        [seen : (__tl_dyn-array i64) (__tl_make-array i64 bcount)]
        (for [i (iterator.range 0 bcount)]
          (match (ir.compiler-ir-block-seq-borrow seq i)
            [(Block lbl _) (ipa_i64_map.insert-ref! (&mut label-to-idx) lbl i)]))
        (for [i (iterator.range 0 bcount)]
          (set! (array-ref succ-off i) succ-buf.len)
          (match (ir.compiler-ir-block-seq-borrow seq i)
            [(Block _ instrs)
              (when
                (> instrs.len 0)
                (let
                  [stamp : i64 (+ i 1)]
                  (match (ir.compiler-ir-instr-seq-borrow
                    instrs
                    (- instrs.len 1))
                    [(Jump dst)
                      (ipa-cfg-add-succ!
                        (& label-to-idx)
                        (&mut seen)
                        stamp
                        (&mut succ-buf)
                        dst)]
                    [(or (Branch _ t f) (TotalEnumBranch _ t f))
                      (ipa-cfg-add-succ!
                        (& label-to-idx)
                        (&mut seen)
                        stamp
                        (&mut succ-buf)
                        t)
                      (ipa-cfg-add-succ!
                        (& label-to-idx)
                        (&mut seen)
                        stamp
                        (&mut succ-buf)
                        f)]
                    [(or (Switch _ def cases _)
                         (TotalEnumSwitch _ def cases _ _))
                      (ipa-cfg-add-succ!
                        (& label-to-idx)
                        (&mut seen)
                        stamp
                        (&mut succ-buf)
                        def)
                      (for [c (iterator.range 0 cases.len)]
                        (match (ir.compiler-ir-switch-case-seq-borrow cases c)
                          [(Case _ target)
                            (ipa-cfg-add-succ!
                              (& label-to-idx)
                              (&mut seen)
                              stamp
                              (&mut succ-buf)
                              target)]))]
                    [_ unit])))]))
        (set! (array-ref succ-off bcount) succ-buf.len)
        ;; Build reverse CSR (preds).
        (let
          [total-edges : i64 succ-buf.len]
          [succ-dst : (__tl_dyn-array i64) succ-buf.slots]
          [pred-counts : (__tl_dyn-array i64) (__tl_make-array i64 bcount)]
          [pred-off : (__tl_dyn-array i64) (__tl_make-array i64 (+ bcount 1))]
          [pred-src : (__tl_dyn-array i64) (__tl_make-array i64 total-edges)]
          [pred-cur : (__tl_dyn-array i64) (__tl_make-array i64 bcount)]
          (for [e (iterator.range 0 total-edges)]
            (let
              [d : i64 (array-ref succ-dst e)]
              (set! (array-ref pred-counts d) (+ (array-ref pred-counts d) 1))))
          (let
            [acc : i64 0]
            (for [i (iterator.range 0 bcount)]
              (set! (array-ref pred-off i) acc)
              (set! (array-ref pred-cur i) acc)
              (+= acc (array-ref pred-counts i)))
            (set! (array-ref pred-off bcount) acc))
          (for [u (iterator.range 0 bcount)]
            (for [e
              (iterator.range
                (array-ref succ-off u)
                (array-ref succ-off (+ u 1)))]
              (let
                [d : i64 (array-ref succ-dst e)]
                [at : i64 (array-ref pred-cur d)]
                (set! (array-ref pred-src at) u)
                (set! (array-ref pred-cur d) (+ at 1)))))
          ;; Iterative DFS for RPO from entry block 0.
          (let
            [visited : (__tl_dyn-array bool) (__tl_make-array bool bcount)]
            [dfs-node : (__tl_dyn-array i64) (__tl_make-array i64 bcount)]
            [dfs-edge : (__tl_dyn-array i64) (__tl_make-array i64 bcount)]
            [post : (__tl_dyn-array i64) (__tl_make-array i64 bcount)]
            [post-len : i64 0]
            [top : i64 0]
            (when
              (> bcount 0)
              (set! (array-ref visited 0) true)
              (set! (array-ref dfs-node 0) 0)
              (set! (array-ref dfs-edge 0) (array-ref succ-off 0))
              (set! top 1))
            (while (> top 0)
              (let
                [u : i64 (array-ref dfs-node (- top 1))]
                [e : i64 (array-ref dfs-edge (- top 1))]
                [end : i64 (array-ref succ-off (+ u 1))]
                (if (< e end)
                  (begin
                    (set! (array-ref dfs-edge (- top 1)) (+ e 1))
                    (let
                      [v : i64 (array-ref succ-dst e)]
                      (unless
                        (array-ref visited v)
                        (set! (array-ref visited v) true)
                        (set! (array-ref dfs-node top) v)
                        (set! (array-ref dfs-edge top) (array-ref succ-off v))
                        (+= top 1))))
                  (begin
                    (-= top 1)
                    (set! (array-ref post post-len) u)
                    (+= post-len 1)))))
            (let
              [rpo : (__tl_dyn-array i64) (__tl_make-array i64 post-len)]
              [rpo-pos : (__tl_dyn-array i64) (__tl_make-array i64 bcount)]
              [idom : (__tl_dyn-array i64) (__tl_make-array i64 bcount)]
              (for [i (iterator.range 0 bcount)]
                (set! (array-ref rpo-pos i) -1)
                (set! (array-ref idom i) -1))
              (for [i (iterator.range 0 post-len)]
                (let
                  [u : i64 (array-ref post (- (- post-len 1) i))]
                  (set! (array-ref rpo i) u)
                  (set! (array-ref rpo-pos u) i)))
              (when (> post-len 0) (set! (array-ref idom 0) 0))
              (let
                [changed : bool true]
                (while changed
                  (set! changed false)
                  (for [ri (iterator.range 1 post-len)]
                    (let
                      [b : i64 (array-ref rpo ri)]
                      [new-idom : i64 -1]
                      (for [pe
                        (iterator.range
                          (array-ref pred-off b)
                          (array-ref pred-off (+ b 1)))]
                        (let
                          [p : i64 (array-ref pred-src pe)]
                          (when
                            (>= (array-ref idom p) 0)
                            (if (< new-idom 0)
                              (set! new-idom p)
                              (set!
                                new-idom
                                (ipa-cfg-intersect
                                  (& idom)
                                  (& rpo-pos)
                                  p
                                  new-idom))))))
                      (when
                        (and (>= new-idom 0) (!= (array-ref idom b) new-idom))
                        (set! (array-ref idom b) new-idom)
                        (set! changed true))))))
              (IpaCfg
                bcount
                label-to-idx
                succ-off
                succ-dst
                pred-off
                pred-src
                rpo
                post-len
                rpo-pos
                idom)))))]))

(defstruct IpaLoops
  (loop-count i64)
  (header (__tl_dyn-array i64))
  (preheader (__tl_dyn-array i64))
  (size (__tl_dyn-array i64))
  (parent (__tl_dyn-array i64))
  ;; Dense membership matrix: member-bits[L * bcount + b] == true iff b in L.
  (members (__tl_dyn-array bool))
  (bcount i64)
  ;; Innermost loop id containing block b, or -1.
  (innermost (__tl_dyn-array i64)))

(define (ipa-loops-contains? [loops : (& IpaLoops)] [loop-id : i64] [b : i64]) : bool
  (array-ref loops.members (+ (* loop-id loops.bcount) b)))

(define (ipa-loops-build-has-child [loops : (& IpaLoops)]) : (__tl_dyn-array
    bool)
  (let
    [has-child : (__tl_dyn-array bool) (__tl_make-array bool loops.loop-count)]
    (for [l (iterator.range 0 loops.loop-count)]
      (let
        [p : i64 (array-ref loops.parent l)]
        (when
          (and (>= p 0) (< p loops.loop-count))
          (set! (array-ref has-child p) true))))
    has-child))

(define (ipa-loops-build [cfg : (& IpaCfg)]) : IpaLoops
  (let
    [bcount : i64 cfg.bcount]
    [header-to-loop : (__tl_dyn-array i64) (__tl_make-array i64 bcount)]
    [loop-count : i64 0]
    (for [i (iterator.range 0 bcount)]
      (set! (array-ref header-to-loop i) -1))
    ;; Discover unique loop headers via dominating backedges u -> h.
    (for [ri (iterator.range 0 cfg.rpo-len)]
      (let
        [u : i64 (array-ref cfg.rpo ri)]
        (for [e
          (iterator.range
            (array-ref cfg.succ-off u)
            (array-ref cfg.succ-off (+ u 1)))]
          (let
            [h : i64 (array-ref cfg.succ-dst e)]
            (when
              (ipa-cfg-dominates? (& cfg.idom) (& cfg.rpo-pos) h u)
              (when
                (< (array-ref header-to-loop h) 0)
                (set! (array-ref header-to-loop h) loop-count)
                (+= loop-count 1)))))))
    (let
      [header : (__tl_dyn-array i64) (__tl_make-array i64 loop-count)]
      [preheader : (__tl_dyn-array i64) (__tl_make-array i64 loop-count)]
      [size : (__tl_dyn-array i64) (__tl_make-array i64 loop-count)]
      [parent : (__tl_dyn-array i64) (__tl_make-array i64 loop-count)]
      [members : (__tl_dyn-array bool)
        (__tl_make-array bool (* loop-count bcount))]
      [innermost : (__tl_dyn-array i64) (__tl_make-array i64 bcount)]
      [stack : (__tl_dyn-array i64) (__tl_make-array i64 bcount)]
      (for [i (iterator.range 0 bcount)]
        (set! (array-ref innermost i) -1))
      (for [l (iterator.range 0 loop-count)]
        (set! (array-ref preheader l) -1)
        (set! (array-ref parent l) -1))
      (for [h (iterator.range 0 bcount)]
        (let
          [l : i64 (array-ref header-to-loop h)]
          (when
            (>= l 0)
            (set! (array-ref header l) h)
            (set! (array-ref members (+ (* l bcount) h)) true)
            (set! (array-ref size l) 1))))
      ;; Populate natural loop bodies by reverse DFS from every backedge latch.
      (for [ri (iterator.range 0 cfg.rpo-len)]
        (let
          [u : i64 (array-ref cfg.rpo ri)]
          (for [e
            (iterator.range
              (array-ref cfg.succ-off u)
              (array-ref cfg.succ-off (+ u 1)))]
            (let
              [h : i64 (array-ref cfg.succ-dst e)]
              [l : i64 (array-ref header-to-loop h)]
              (when
                (and
                  (>= l 0)
                  (ipa-cfg-dominates? (& cfg.idom) (& cfg.rpo-pos) h u))
                (let
                  [base : i64 (* l bcount)]
                  [top : i64 0]
                  (unless
                    (array-ref members (+ base u))
                    (set! (array-ref members (+ base u)) true)
                    (set! (array-ref size l) (+ (array-ref size l) 1))
                    (set! (array-ref stack 0) u)
                    (set! top 1))
                  (while (> top 0)
                    (-= top 1)
                    (let
                      [cur : i64 (array-ref stack top)]
                      (for [pe
                        (iterator.range
                          (array-ref cfg.pred-off cur)
                          (array-ref cfg.pred-off (+ cur 1)))]
                        (let
                          [p : i64 (array-ref cfg.pred-src pe)]
                          (when
                            (and
                              (>= (array-ref cfg.rpo-pos p) 0)
                              (not (array-ref members (+ base p))))
                            (set! (array-ref members (+ base p)) true)
                            (set! (array-ref size l) (+ (array-ref size l) 1))
                            (set! (array-ref stack top) p)
                            (+= top 1))))))))))))
      ;; Verified single dominating preheader: unique reachable outside pred P
      ;; of header h that dominates h (not h itself).
      (for [l (iterator.range 0 loop-count)]
        (let
          [h : i64 (array-ref header l)]
          [base : i64 (* l bcount)]
          [out-pred : i64 -1]
          [out-count : i64 0]
          (for [pe
            (iterator.range
              (array-ref cfg.pred-off h)
              (array-ref cfg.pred-off (+ h 1)))]
            (let
              [p : i64 (array-ref cfg.pred-src pe)]
              (when
                (and
                  (>= (array-ref cfg.rpo-pos p) 0)
                  (not (array-ref members (+ base p))))
                (set! out-pred p)
                (+= out-count 1))))
          (when
            (and
              (= out-count 1)
              (>= out-pred 0)
              (!= out-pred h)
              (ipa-cfg-dominates? (& cfg.idom) (& cfg.rpo-pos) out-pred h))
            (set! (array-ref preheader l) out-pred))))
      ;; Compute innermost loop per block and parent loop per loop.
      (for [b (iterator.range 0 bcount)]
        (let
          [best : i64 -1]
          [best-sz : i64 (+ bcount 1)]
          (for [l (iterator.range 0 loop-count)]
            (when
              (and
                (array-ref members (+ (* l bcount) b))
                (< (array-ref size l) best-sz))
              (set! best l)
              (set! best-sz (array-ref size l))))
          (set! (array-ref innermost b) best)))
      (for [l (iterator.range 0 loop-count)]
        (let
          [h : i64 (array-ref header l)]
          [lsz : i64 (array-ref size l)]
          [best : i64 -1]
          [best-sz : i64 (+ bcount 1)]
          (for [p (iterator.range 0 loop-count)]
            (when
              (and
                (!= p l)
                (> (array-ref size p) lsz)
                (< (array-ref size p) best-sz)
                (array-ref members (+ (* p bcount) h)))
              (set! best p)
              (set! best-sz (array-ref size p))))
          (set! (array-ref parent l) best)))
      (IpaLoops
        loop-count
        header
        preheader
        size
        parent
        members
        bcount
        innermost))))

;; ---------------------------------------------------------------------------
;; Phase 1: Deterministic Tarjan SCC over eligible functions
;; ---------------------------------------------------------------------------
(defstruct IpaSccGraph
  (fn-count i64)
  (edge-off (__tl_dyn-array i64))
  (edge-dst (__tl_dyn-array i64))
  (scc-of (__tl_dyn-array i64))
  (scc-count i64)
  (scc-size (__tl_dyn-array i64))
  (has-self-edge (__tl_dyn-array bool)))

(define (ipa-scc-build
  [functions : (& ir.CompilerIrFunctionSeq)]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [eligible : (& (__tl_dyn-array bool))]) : IpaSccGraph
  (let
    [n : i64 functions.len]
    [edge-off : (__tl_dyn-array i64) (__tl_make-array i64 (+ n 1))]
    [edge-dst : (__tl_dyn-array i64) (__tl_make-array i64 (+ (* n 2) 4))]
    [edge-len : i64 0]
    [seen : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    [has-self : (__tl_dyn-array bool) (__tl_make-array bool n)]
    (for [f (iterator.range 0 n)]
      (set! (array-ref edge-off f) edge-len)
      (when
        (array-ref eligible f)
        (let
          [stamp : i64 (+ f 1)]
          (match (ir.compiler-ir-function-seq-borrow functions f)
            [(Function _ _ _ _ blocks _ _)
              (match blocks
                [(Array seq)
                  (for [b (iterator.range 0 seq.len)]
                    (match (ir.compiler-ir-block-seq-borrow seq b)
                      [(Block _ instrs)
                        (for [i (iterator.range 0 instrs.len)]
                          (let
                            [callee-id : i64
                              (match (ir.compiler-ir-instr-seq-borrow instrs i)
                                [(Call _ cname args _)
                                  (if (ipa-pack-call-args-non-sret? args)
                                    (ir.compiler-ir-symbol-id cname)
                                    -1)]
                                [(TailCall cname args _)
                                  (if (ipa-pack-call-args-non-sret? args)
                                    (ir.compiler-ir-symbol-id cname)
                                    -1)]
                                [_ -1])]
                            (when
                              (>= callee-id 0)
                              (let
                                [g : i64
                                  (ipa_i64_map.get-value-or
                                    fn-id-to-idx
                                    callee-id
                                    -1)]
                                (when
                                  (and (>= g 0) (array-ref eligible g))
                                  (when
                                    (= g f)
                                    (set! (array-ref has-self f) true))
                                  (when
                                    (!= (array-ref seen g) stamp)
                                    (set! (array-ref seen g) stamp)
                                    (let
                                      [cur : i64 edge-len]
                                      (when
                                        (>= cur (array-length edge-dst))
                                        (let
                                          [cap : i64
                                            (* (array-length edge-dst) 2)]
                                          [grown : (__tl_dyn-array i64)
                                            (__tl_make-array i64 cap)]
                                          (for [k (iterator.range 0 cur)]
                                            (set!
                                              (array-ref grown k)
                                              (array-ref edge-dst k)))
                                          (set! edge-dst grown)))
                                      (set! (array-ref edge-dst cur) g)
                                      (set! edge-len (+ cur 1)))))))))]))])]))))
    (set! (array-ref edge-off n) edge-len)
    ;; Iterative Tarjan SCC over eligible nodes in index order.
    (let
      [index-of : (__tl_dyn-array i64) (__tl_make-array i64 n)]
      [lowlink : (__tl_dyn-array i64) (__tl_make-array i64 n)]
      [on-stack : (__tl_dyn-array bool) (__tl_make-array bool n)]
      [tarjan-stack : (__tl_dyn-array i64) (__tl_make-array i64 n)]
      [tarjan-top : i64 0]
      [call-node : (__tl_dyn-array i64) (__tl_make-array i64 n)]
      [call-edge : (__tl_dyn-array i64) (__tl_make-array i64 n)]
      [call-top : i64 0]
      [next-idx : i64 0]
      [scc-of : (__tl_dyn-array i64) (__tl_make-array i64 n)]
      [scc-size : (__tl_dyn-array i64) (__tl_make-array i64 n)]
      [scc-count : i64 0]
      (for [i (iterator.range 0 n)]
        (set! (array-ref index-of i) -1)
        (set! (array-ref scc-of i) -1))
      (for [start (iterator.range 0 n)]
        (when
          (and (array-ref eligible start) (< (array-ref index-of start) 0))
          (set! (array-ref index-of start) next-idx)
          (set! (array-ref lowlink start) next-idx)
          (+= next-idx 1)
          (set! (array-ref tarjan-stack tarjan-top) start)
          (+= tarjan-top 1)
          (set! (array-ref on-stack start) true)
          (set! (array-ref call-node 0) start)
          (set! (array-ref call-edge 0) (array-ref edge-off start))
          (set! call-top 1)
          (while (> call-top 0)
            (let
              [u : i64 (array-ref call-node (- call-top 1))]
              [e : i64 (array-ref call-edge (- call-top 1))]
              [end : i64 (array-ref edge-off (+ u 1))]
              (if (< e end)
                (begin
                  (set! (array-ref call-edge (- call-top 1)) (+ e 1))
                  (let
                    [v : i64 (array-ref edge-dst e)]
                    (cond
                      [(< (array-ref index-of v) 0)
                        (set! (array-ref index-of v) next-idx)
                        (set! (array-ref lowlink v) next-idx)
                        (+= next-idx 1)
                        (set! (array-ref tarjan-stack tarjan-top) v)
                        (+= tarjan-top 1)
                        (set! (array-ref on-stack v) true)
                        (set! (array-ref call-node call-top) v)
                        (set!
                          (array-ref call-edge call-top)
                          (array-ref edge-off v))
                        (+= call-top 1)]
                      [(array-ref on-stack v)
                        (when
                          (< (array-ref index-of v) (array-ref lowlink u))
                          (set! (array-ref lowlink u) (array-ref index-of v)))]
                      [else unit])))
                (begin
                  (-= call-top 1)
                  (when
                    (> call-top 0)
                    (let
                      [parent-u : i64 (array-ref call-node (- call-top 1))]
                      (when
                        (< (array-ref lowlink u) (array-ref lowlink parent-u))
                        (set!
                          (array-ref lowlink parent-u)
                          (array-ref lowlink u)))))
                  (when
                    (= (array-ref lowlink u) (array-ref index-of u))
                    (let
                      [sz : i64 0]
                      [done? : bool false]
                      (while (and (not done?) (> tarjan-top 0))
                        (-= tarjan-top 1)
                        (let
                          [w : i64 (array-ref tarjan-stack tarjan-top)]
                          (set! (array-ref on-stack w) false)
                          (set! (array-ref scc-of w) scc-count)
                          (+= sz 1)
                          (when (= w u) (set! done? true))))
                      (set! (array-ref scc-size scc-count) sz)
                      (+= scc-count 1)))))))))
      (IpaSccGraph n edge-off edge-dst scc-of scc-count scc-size has-self))))

;; ---------------------------------------------------------------------------
;; Pack plan representation
;; ---------------------------------------------------------------------------
(defstruct IpaPackPlan
  ;; Per-function plan kind: 0 = none, 1 = SCC, 2 = loop-invariant.
  (fn-kind (__tl_dyn-array i64))
  ;; Per-function packed parameter bitmask (in that function's param indices).
  (fn-mask (__tl_dyn-array i64))
  ;; Per-function SCC id when fn-kind == 1, else -1.
  (fn-scc (__tl_dyn-array i64))
  ;; Per-function minted clone symbol id, or -1.
  (fn-clone-sym (__tl_dyn-array i64))
  ;; Per-function slot count N (number of 8-byte words in ctx).
  (fn-slot-count (__tl_dyn-array i64))
  ;; Per-function parameter -> word0 slot index (-1 if not packed or dead).
  ;; Indexed as [f * ipa-pack-max-params + p].
  (param-slot0 (__tl_dyn-array i64))
  ;; Per-function parameter -> word1 slot index (-1 unless 2-word fat-ref live).
  (param-slot1 (__tl_dyn-array i64))
  ;; Per-function parameter -> word-only fat-ref flag (true iff every use in
  ;; F is Word 0/1; skips Pack inside F__ipa_pack).
  (param-word-only (__tl_dyn-array bool))
  ;; Total packed functions count.
  (packed-count i64))

(define (ipa-plan-slot0 [plan : (& IpaPackPlan)] [f : i64] [p : i64]) : i64
  (array-ref plan.param-slot0 (+ (* f ipa-pack-max-params) p)))

(define (ipa-plan-slot1 [plan : (& IpaPackPlan)] [f : i64] [p : i64]) : i64
  (array-ref plan.param-slot1 (+ (* f ipa-pack-max-params) p)))

(define (ipa-plan-word-only? [plan : (& IpaPackPlan)] [f : i64] [p : i64]) : bool
  (array-ref plan.param-word-only (+ (* f ipa-pack-max-params) p)))

;; Inspect uses of every parameter in function `f`:
;; - `use-any[p]`: param var has >=1 use anywhere in `f`.
;; - `word0-used[p]`, `word1-used[p]`: fat-ref param has Word 0 / Word 1 uses.
;; - `non-word-used[p]`: fat-ref param has a use that is NOT Word 0/1.
(defstruct IpaParamUses
  (use-any (__tl_dyn-array bool))
  (word0-used (__tl_dyn-array bool))
  (word1-used (__tl_dyn-array bool))
  (non-word-used (__tl_dyn-array bool)))

(define (ipa-scan-param-uses
  [params : (& params ir.CompilerIrParamSeq)]
  [vars : i64]
  [blocks : (& blocks ir.CompilerIrBlockList)]
  [skip-scc-id : i64]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [scc-of : (& (__tl_dyn-array i64))]) : IpaParamUses
  (let
    [np : i64 params.len]
    [use-any : (__tl_dyn-array bool) (__tl_make-array bool np)]
    [word0-used : (__tl_dyn-array bool) (__tl_make-array bool np)]
    [word1-used : (__tl_dyn-array bool) (__tl_make-array bool np)]
    [non-word-used : (__tl_dyn-array bool) (__tl_make-array bool np)]
    [var-to-p : (__tl_dyn-array i64) (__tl_make-array i64 (+ vars 1))]
    [uses : ir.CompilerIrUseList (ir.compiler-ir-use-list-new)]
    (for [i (iterator.range 0 (+ vars 1))]
      (set! (array-ref var-to-p i) -1))
    (for [p (iterator.range 0 np)]
      (let
        [v : i64 (ipa-pack-param-var params p)]
        (when (and (>= v 0) (< v vars)) (set! (array-ref var-to-p v) p))))
    (match blocks
      [(Array seq)
        (for [b (iterator.range 0 seq.len)]
          (match (ir.compiler-ir-block-seq-borrow seq b)
            [(Block _ instrs)
              (for [i (iterator.range 0 instrs.len)]
                (let
                  [instr (ir.compiler-ir-instr-seq-borrow instrs i)]
                  ;; Ignore intra-SCC call arguments that will be replaced by
                  ;; forwarding `ctx` (they won't remain uses of the packed
                  ;; param in F__ipa_pack).
                  [intra-scc? : bool
                    (if (< skip-scc-id 0)
                      false
                      (match instr
                        [(or (Call _ cname _ _) (TailCall cname _ _))
                          (let
                            [g : i64
                              (ipa_i64_map.get-value-or
                                fn-id-to-idx
                                (ir.compiler-ir-symbol-id cname)
                                -1)]
                            (and (>= g 0) (= (array-ref scc-of g) skip-scc-id)))]
                        [_ false]))]
                  (unless
                    intra-scc?
                    (match instr
                      [(Word _ (Var src) lane _)
                        (when
                          (and (>= src 0) (< src vars))
                          (let
                            [p : i64 (array-ref var-to-p src)]
                            (when
                              (>= p 0)
                              (set! (array-ref use-any p) true)
                              (cond
                                [(= lane 0)
                                  (set! (array-ref word0-used p) true)]
                                [(= lane 1)
                                  (set! (array-ref word1-used p) true)]
                                [else (set! (array-ref non-word-used p) true)]))))]
                      [_
                        (set! uses.len 0)
                        (ir.compiler-ir-instr-uses-into! instr (&mut uses))
                        (for [u (& uses)]
                          (when
                            (and
                              (= u.kind (ir.CompilerIrUseKind.VarUse))
                              (>= u.id 0)
                              (< u.id vars))
                            (let
                              [p : i64 (array-ref var-to-p u.id)]
                              (when
                                (>= p 0)
                                (set! (array-ref use-any p) true)
                                (set! (array-ref non-word-used p) true)))))]))))]))])
    (IpaParamUses use-any word0-used word1-used non-word-used)))

;; ---------------------------------------------------------------------------
;; Phase 1b: Analyze recursive SCCs (self-recursive & mutual SCCs)
;; ---------------------------------------------------------------------------
(define (ipa-analyze-self-scc!
  [type-segment-bases : i64]
  [functions : (& ir.CompilerIrFunctionSeq)]
  [packable-mask : (& (__tl_dyn-array i64))]
  [f : i64]
  [scc-id : i64]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [scc-of : (& (__tl_dyn-array i64))]
  [plan : (&mut IpaPackPlan)]) : unit
  (match (ir.compiler-ir-function-seq-borrow functions f)
    [(Function fname params _ vars blocks _ _)
      (let
        [inv-mask : i64 (array-ref packable-mask f)]
        [ok? : bool (> inv-mask 0)]
        [self-call-count : i64 0]
        [has-tail-self? : bool false]
        [first-self-blk : i64 -1]
        (match blocks
          [(Array seq)
            (for [b (iterator.range 0 seq.len)]
              (when (not ok?) (break))
              (match (ir.compiler-ir-block-seq-borrow seq b)
                [(Block _ instrs)
                  (for [i (iterator.range 0 instrs.len)]
                    (when (not ok?) (break))
                    (match (ir.compiler-ir-instr-seq-borrow instrs i)
                      [(or (Call _ cname args _) (TailCall cname args _))
                        (when
                          (ir.compiler-ir-symbol-eq? cname fname)
                          (+= self-call-count 1)
                          (when (< first-self-blk 0) (set! first-self-blk b))
                          (match (ir.compiler-ir-instr-seq-borrow instrs i)
                            [(TailCall _ _ _) (set! has-tail-self? true)]
                            [_ unit])
                          (if (or
                            (not (ipa-pack-call-args-non-sret? args))
                            (!=
                              (ir.compiler-ir-call-args-count args)
                              params.len))
                            (set! ok? false)
                            (for [p (iterator.range 0 params.len)]
                              (when
                                (ipa-mask-has? inv-mask p)
                                (let
                                  [pv : i64 (ipa-pack-param-var params p)]
                                  [same? : bool
                                    (match (ipa-pack-call-arg-borrow args p)
                                      [(Var av) (= av pv)]
                                      [_ false])]
                                  (unless
                                    same?
                                    (set!
                                      inv-mask
                                      (bit-and
                                        inv-mask
                                        (bit-not (ipa-mask-bit p))))))))))]
                      [_ unit]))]))])
        ;; Require fan-out/iterative recursion (at least 2 self-call sites, a
        ;; self-TailCall, or a self-call inside a natural loop). Wrapping a
        ;; single non-loop non-tail self-call (e.g., cold/guard retry) pays
        ;; wrapper pack+call+unpack overhead on every base-case entry.
        (when
          (and ok? (= self-call-count 1) (not has-tail-self?))
          (let
            [cfg : IpaCfg (ipa-cfg-build blocks)]
            [loops : IpaLoops (ipa-loops-build (& cfg))]
            (when
              (or
                (< first-self-blk 0)
                (>= first-self-blk cfg.bcount)
                (< (array-ref loops.innermost first-self-blk) 0))
              (set! ok? false))))
        (when
          (and
            ok?
            (> self-call-count 0)
            (>=
              (ipa-pack-mask-words type-segment-bases params inv-mask)
              ipa-pack-min-packed-words)
            (>= (ipa-pack-mask-gp-words type-segment-bases params inv-mask) 2))
          (let
            [puses : IpaParamUses
              (ipa-scan-param-uses
                params
                vars
                blocks
                scc-id
                fn-id-to-idx
                scc-of)]
            [slot : i64 0]
            [base : i64 (* f ipa-pack-max-params)]
            (for [p (iterator.range 0 params.len)]
              (when
                (ipa-mask-has? inv-mask p)
                (let
                  [kind : i64
                    (match (ir.compiler-ir-param-seq-borrow params p)
                      [(Param _ ty _)
                        (ipa-pack-param-kind type-segment-bases ty)])]
                  (cond
                    [(= kind 1)
                      (when
                        (array-ref puses.use-any p)
                        (set! (array-ref plan.param-slot0 (+ base p)) slot)
                        (+= slot 1))]
                    [(= kind 2)
                      (let
                        [wonly? : bool (not (array-ref puses.non-word-used p))]
                        (set!
                          (array-ref plan.param-word-only (+ base p))
                          wonly?)
                        (if wonly?
                          (begin
                            (when
                              (array-ref puses.word0-used p)
                              (set!
                                (array-ref plan.param-slot0 (+ base p))
                                slot)
                              (+= slot 1))
                            (when
                              (array-ref puses.word1-used p)
                              (set!
                                (array-ref plan.param-slot1 (+ base p))
                                slot)
                              (+= slot 1)))
                          (when
                            (array-ref puses.use-any p)
                            (set! (array-ref plan.param-slot0 (+ base p)) slot)
                            (+= slot 1)
                            (set! (array-ref plan.param-slot1 (+ base p)) slot)
                            (+= slot 1))))]
                    [else unit]))))
            (when
              (and (>= slot 1) (<= slot ipa-pack-max-slots))
              (set! (array-ref plan.fn-kind f) ipa-pack-kind-scc)
              (set! (array-ref plan.fn-mask f) inv-mask)
              (set! (array-ref plan.fn-scc f) scc-id)
              (set! (array-ref plan.fn-slot-count f) slot)
              (+= plan.packed-count 1)))))]))

;; Mutually-recursive SCC (size >= 2): align packable parameters across all
;; members in `members[0..mcount-1]` using canonical representative `members[0]`.
(define (ipa-analyze-mutual-scc!
  [type-segment-bases : i64]
  [functions : (& ir.CompilerIrFunctionSeq)]
  [packable-mask : (& (__tl_dyn-array i64))]
  [scc-id : i64]
  [members : (& (__tl_dyn-array i64))]
  [mcount : i64]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [scc-of : (& (__tl_dyn-array i64))]
  [plan : (&mut IpaPackPlan)]) : unit
  (let
    [rep : i64 (array-ref members 0)]
    [rep-mask : i64 (array-ref packable-mask rep)]
    (when (= rep-mask 0) (return unit))
    (match (ir.compiler-ir-function-seq-borrow functions rep)
      [(Function _ rep-params _ _ _ _ _)
        (let
          [k : i64 0]
          [cand-rep-p : (__tl_dyn-array i64)
            (__tl_make-array i64 ipa-pack-max-params)]
          [cand-alive : (__tl_dyn-array bool)
            (__tl_make-array bool ipa-pack-max-params)]
          (for [p (iterator.range 0 rep-params.len)]
            (when
              (ipa-mask-has? rep-mask p)
              (set! (array-ref cand-rep-p k) p)
              (set! (array-ref cand-alive k) true)
              (+= k 1)))
          (when (= k 0) (return unit))
          ;; member-pos[fn] -> 0..mcount-1
          (let
            [mpos : ipa_i64_map.Map
              (ipa_i64_map.with-capacity (+ (* mcount 2) 1))]
            ;; map-p[m * k + j] = parameter index in members[m] for candidate j
            [map-p : (__tl_dyn-array i64) (__tl_make-array i64 (* mcount k))]
            [visited : (__tl_dyn-array bool) (__tl_make-array bool mcount)]
            [queue : (__tl_dyn-array i64) (__tl_make-array i64 mcount)]
            [qhead : i64 0]
            [qtail : i64 1]
            [ok? : bool true]
            (for [m (iterator.range 0 mcount)]
              (ipa_i64_map.insert-ref! (&mut mpos) (array-ref members m) m)
              (for [j (iterator.range 0 k)]
                (set! (array-ref map-p (+ (* m k) j)) -1)))
            (for [j (iterator.range 0 k)]
              (set! (array-ref map-p j) (array-ref cand-rep-p j)))
            (set! (array-ref visited 0) true)
            (set! (array-ref queue 0) 0)
            ;; BFS discovery of each SCC member's aligned parameter positions.
            (while (and ok? (< qhead qtail))
              (let
                [mf : i64 (array-ref queue qhead)]
                [f : i64 (array-ref members mf)]
                (+= qhead 1)
                (match (ir.compiler-ir-function-seq-borrow functions f)
                  [(Function _ f-params _ _ f-blocks _ _)
                    (match f-blocks
                      [(Array seq)
                        (for [b (iterator.range 0 seq.len)]
                          (when (not ok?) (break))
                          (match (ir.compiler-ir-block-seq-borrow seq b)
                            [(Block _ instrs)
                              (for [i (iterator.range 0 instrs.len)]
                                (when (not ok?) (break))
                                (match (ir.compiler-ir-instr-seq-borrow
                                  instrs
                                  i)
                                  [(or (Call _ cname args _)
                                       (TailCall cname args _))
                                    (let
                                      [g : i64
                                        (ipa_i64_map.get-value-or
                                          fn-id-to-idx
                                          (ir.compiler-ir-symbol-id cname)
                                          -1)]
                                      (when
                                        (and
                                          (>= g 0)
                                          (= (array-ref scc-of g) scc-id))
                                        (let
                                          [mg : i64
                                            (ipa_i64_map.get-value-or
                                              (& mpos)
                                              g
                                              -1)]
                                          (match (ir.compiler-ir-function-seq-borrow
                                            functions
                                            g)
                                            [(Function _ g-params _ _ _ _ _)
                                              (if (or
                                                (< mg 0)
                                                (not
                                                  (ipa-pack-call-args-non-sret?
                                                    args))
                                                (!=
                                                  (ir.compiler-ir-call-args-count
                                                    args)
                                                  g-params.len))
                                                (set! ok? false)
                                                (unless
                                                  (array-ref visited mg)
                                                  (let
                                                    [g-mask : i64
                                                      (array-ref
                                                        packable-mask
                                                        g)]
                                                    [used-g : i64 0]
                                                    (for [j
                                                      (iterator.range 0 k)]
                                                      (when
                                                        (array-ref cand-alive j)
                                                        (let
                                                          [fp : i64
                                                            (array-ref
                                                              map-p
                                                              (+ (* mf k) j))]
                                                          [fv : i64
                                                            (ipa-pack-param-var
                                                              f-params
                                                              fp)]
                                                          [found : i64 -1]
                                                          (for [gp
                                                            (iterator.range
                                                              0
                                                              g-params.len)]
                                                            (when
                                                              (and
                                                                (ipa-mask-has?
                                                                  g-mask
                                                                  gp)
                                                                (not
                                                                  (ipa-mask-has?
                                                                    used-g
                                                                    gp)))
                                                              (let
                                                                [arg-ok? : bool
                                                                  (match (ipa-pack-call-arg-borrow
                                                                    args
                                                                    gp)
                                                                    [(Var av)
                                                                      (= av fv)]
                                                                    [_ false])]
                                                                (when
                                                                  (and
                                                                    arg-ok?
                                                                    (match (ir.compiler-ir-param-seq-borrow
                                                                      f-params
                                                                      fp)
                                                                      [(Param
                                                                          _
                                                                          fty
                                                                          _)
                                                                        (match (ir.compiler-ir-param-seq-borrow
                                                                          g-params
                                                                          gp)
                                                                          [(Param
                                                                              _
                                                                              gty
                                                                              _)
                                                                            (ast.ast-type-eq-with-seg-bases?
                                                                              type-segment-bases
                                                                              (ast.ty-node-persist
                                                                                fty)
                                                                              (ast.ty-node-persist
                                                                                gty))])]))
                                                                  (set!
                                                                    found
                                                                    gp)
                                                                  (break)))))
                                                          (if (>= found 0)
                                                            (begin
                                                              (set!
                                                                (array-ref
                                                                  map-p
                                                                  (+ (* mg k) j))
                                                                found)
                                                              (set!
                                                                used-g
                                                                (bit-or
                                                                  used-g
                                                                  (ipa-mask-bit
                                                                    found))))
                                                            (set!
                                                              (array-ref
                                                                cand-alive
                                                                j)
                                                              false)))))
                                                    (set!
                                                      (array-ref visited mg)
                                                      true)
                                                    (set!
                                                      (array-ref queue qtail)
                                                      mg)
                                                    (+= qtail 1))))]))))]
                                  [_ unit]))]))])])))
            (when (or (not ok?) (!= qtail mcount)) (return unit))
            ;; Verify fixed point across ALL intra-SCC call edges.
            (for [mf (iterator.range 0 mcount)]
              (when (not ok?) (break))
              (let
                [f : i64 (array-ref members mf)]
                (match (ir.compiler-ir-function-seq-borrow functions f)
                  [(Function _ f-params _ _ f-blocks _ _)
                    (match f-blocks
                      [(Array seq)
                        (for [b (iterator.range 0 seq.len)]
                          (when (not ok?) (break))
                          (match (ir.compiler-ir-block-seq-borrow seq b)
                            [(Block _ instrs)
                              (for [i (iterator.range 0 instrs.len)]
                                (when (not ok?) (break))
                                (match (ir.compiler-ir-instr-seq-borrow
                                  instrs
                                  i)
                                  [(or (Call _ cname args _)
                                       (TailCall cname args _))
                                    (let
                                      [g : i64
                                        (ipa_i64_map.get-value-or
                                          fn-id-to-idx
                                          (ir.compiler-ir-symbol-id cname)
                                          -1)]
                                      (when
                                        (and
                                          (>= g 0)
                                          (= (array-ref scc-of g) scc-id))
                                        (let
                                          [mg : i64
                                            (ipa_i64_map.get-value-or
                                              (& mpos)
                                              g
                                              -1)]
                                          (match (ir.compiler-ir-function-seq-borrow
                                            functions
                                            g)
                                            [(Function _ g-params _ _ _ _ _)
                                              (if (or
                                                (< mg 0)
                                                (not
                                                  (ipa-pack-call-args-non-sret?
                                                    args))
                                                (!=
                                                  (ir.compiler-ir-call-args-count
                                                    args)
                                                  g-params.len))
                                                (set! ok? false)
                                                (for [j (iterator.range 0 k)]
                                                  (when
                                                    (array-ref cand-alive j)
                                                    (let
                                                      [fp : i64
                                                        (array-ref
                                                          map-p
                                                          (+ (* mf k) j))]
                                                      [gp : i64
                                                        (array-ref
                                                          map-p
                                                          (+ (* mg k) j))]
                                                      [fv : i64
                                                        (ipa-pack-param-var
                                                          f-params
                                                          fp)]
                                                      [same? : bool
                                                        (and
                                                          (>= gp 0)
                                                          (match (ipa-pack-call-arg-borrow
                                                            args
                                                            gp)
                                                            [(Var av) (= av fv)]
                                                            [_ false]))]
                                                      (unless
                                                        same?
                                                        (set!
                                                          (array-ref
                                                            cand-alive
                                                            j)
                                                          false))))))]))))]
                                  [_ unit]))]))])])))
            (when (not ok?) (return unit))
            ;; Count surviving aligned words and union liveness across all SCC members.
            (let
              [total-words : i64 0]
              [total-gp : i64 0]
              (for [j (iterator.range 0 k)]
                (when
                  (array-ref cand-alive j)
                  (let
                    [rp : i64 (array-ref cand-rep-p j)]
                    (match (ir.compiler-ir-param-seq-borrow rep-params rp)
                      [(Param _ ty _)
                        (+=
                          total-words
                          (ipa-pack-param-kind type-segment-bases ty))
                        (+=
                          total-gp
                          (ipa-pack-param-gp-words type-segment-bases ty))]))))
              (when
                (or (< total-words ipa-pack-min-packed-words) (< total-gp 2))
                (return unit))
              ;; Check per-candidate liveness across ALL members of the SCC.
              (let
                [any-use : (__tl_dyn-array bool) (__tl_make-array bool k)]
                [any-w0 : (__tl_dyn-array bool) (__tl_make-array bool k)]
                [any-w1 : (__tl_dyn-array bool) (__tl_make-array bool k)]
                [any-whole : (__tl_dyn-array bool) (__tl_make-array bool k)]
                [cand-slot0 : (__tl_dyn-array i64) (__tl_make-array i64 k)]
                [cand-slot1 : (__tl_dyn-array i64) (__tl_make-array i64 k)]
                [slot : i64 0]
                (for [j (iterator.range 0 k)]
                  (set! (array-ref cand-slot0 j) -1)
                  (set! (array-ref cand-slot1 j) -1))
                (for [m (iterator.range 0 mcount)]
                  (let
                    [f : i64 (array-ref members m)]
                    (match (ir.compiler-ir-function-seq-borrow functions f)
                      [(Function _ f-params _ f-vars f-blocks _ _)
                        (let
                          [puses : IpaParamUses
                            (ipa-scan-param-uses
                              f-params
                              f-vars
                              f-blocks
                              scc-id
                              fn-id-to-idx
                              scc-of)]
                          (for [j (iterator.range 0 k)]
                            (when
                              (array-ref cand-alive j)
                              (let
                                [fp : i64 (array-ref map-p (+ (* m k) j))]
                                (when
                                  (array-ref puses.use-any fp)
                                  (set! (array-ref any-use j) true))
                                (when
                                  (array-ref puses.word0-used fp)
                                  (set! (array-ref any-w0 j) true))
                                (when
                                  (array-ref puses.word1-used fp)
                                  (set! (array-ref any-w1 j) true))
                                (when
                                  (array-ref puses.non-word-used fp)
                                  (set! (array-ref any-whole j) true))))))])))
                (for [j (iterator.range 0 k)]
                  (when
                    (array-ref cand-alive j)
                    (let
                      [rp : i64 (array-ref cand-rep-p j)]
                      [kind : i64
                        (match (ir.compiler-ir-param-seq-borrow rep-params rp)
                          [(Param _ ty _)
                            (ipa-pack-param-kind type-segment-bases ty)])]
                      (cond
                        [(= kind 1)
                          (when
                            (array-ref any-use j)
                            (set! (array-ref cand-slot0 j) slot)
                            (+= slot 1))]
                        [(= kind 2)
                          (if (not (array-ref any-whole j))
                            (begin
                              (when
                                (array-ref any-w0 j)
                                (set! (array-ref cand-slot0 j) slot)
                                (+= slot 1))
                              (when
                                (array-ref any-w1 j)
                                (set! (array-ref cand-slot1 j) slot)
                                (+= slot 1)))
                            (when
                              (array-ref any-use j)
                              (set! (array-ref cand-slot0 j) slot)
                              (+= slot 1)
                              (set! (array-ref cand-slot1 j) slot)
                              (+= slot 1)))]
                        [else unit]))))
                (when (or (< slot 1) (> slot ipa-pack-max-slots)) (return unit))
                ;; Commit identical shared slot layout for every SCC member.
                (for [m (iterator.range 0 mcount)]
                  (let
                    [f : i64 (array-ref members m)]
                    [base : i64 (* f ipa-pack-max-params)]
                    [fmask : i64 0]
                    (match (ir.compiler-ir-function-seq-borrow functions f)
                      [(Function _ f-params _ f-vars f-blocks _ _)
                        (let
                          [puses : IpaParamUses
                            (ipa-scan-param-uses
                              f-params
                              f-vars
                              f-blocks
                              scc-id
                              fn-id-to-idx
                              scc-of)]
                          (for [j (iterator.range 0 k)]
                            (when
                              (array-ref cand-alive j)
                              (let
                                [fp : i64 (array-ref map-p (+ (* m k) j))]
                                (set! fmask (bit-or fmask (ipa-mask-bit fp)))
                                (set!
                                  (array-ref plan.param-slot0 (+ base fp))
                                  (array-ref cand-slot0 j))
                                (set!
                                  (array-ref plan.param-slot1 (+ base fp))
                                  (array-ref cand-slot1 j))
                                (set!
                                  (array-ref plan.param-word-only (+ base fp))
                                  (not (array-ref puses.non-word-used fp)))))))])
                    (set! (array-ref plan.fn-kind f) ipa-pack-kind-scc)
                    (set! (array-ref plan.fn-mask f) fmask)
                    (set! (array-ref plan.fn-scc f) scc-id)
                    (set! (array-ref plan.fn-slot-count f) slot)
                    (+= plan.packed-count 1)))))))])))

;; ---------------------------------------------------------------------------
;; Phase 2: Loop-invariant call-site analysis (Case 2a)
;; ---------------------------------------------------------------------------
(defstruct IpaLoopSite
  (caller i64)
  (block i64)
  (instr i64)
  (callee i64)
  (inv-mask i64))

(define (ipa-caller-has-tailcall-or-candidate?
  [blocks : (& ir.CompilerIrBlockList)]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [eligible : (& (__tl_dyn-array bool))]
  [caller-idx : i64]) : i64
  ;; Returns: -1 if caller contains any TailCall/TailCallIndirect (unsafe to
  ;; insert entry Alloc without blocking sibling TCO); 1 if caller has a direct
  ;; Call to an eligible callee (f != caller); 0 otherwise.
  (let
    [found-cand? : bool false]
    (match blocks
      [(Array seq)
        (for [b (iterator.range 0 seq.len)]
          (match (ir.compiler-ir-block-seq-borrow seq b)
            [(Block _ instrs)
              (for [i (iterator.range 0 instrs.len)]
                (match (ir.compiler-ir-instr-seq-borrow instrs i)
                  [(or (TailCall _ _ _) (TailCallIndirect _ _ _)) (return -1)]
                  [(Call _ cname args _)
                    (when
                      (ipa-pack-call-args-non-sret? args)
                      (let
                        [g : i64
                          (ipa_i64_map.get-value-or
                            fn-id-to-idx
                            (ir.compiler-ir-symbol-id cname)
                            -1)]
                        (when
                          (and
                            (>= g 0)
                            (!= g caller-idx)
                            (array-ref eligible g))
                          (set! found-cand? true))))]
                  [_ unit]))]))])
    (if found-cand?
      1
      0)))

;; Per-var single-def block map for a caller:
;;   -3 = unseen, -2 = multi-def or addr-taken (unsafe), -1 = param, >=0 = block
(define (ipa-build-def-blocks
  [params : (& params ir.CompilerIrParamSeq)]
  [vars : i64]
  [blocks : (& blocks ir.CompilerIrBlockList)]) : (__tl_dyn-array i64)
  (let
    [def-blk : (__tl_dyn-array i64) (__tl_make-array i64 (+ vars 1))]
    (for [i (iterator.range 0 (+ vars 1))]
      (set! (array-ref def-blk i) -3))
    (for [p (iterator.range 0 params.len)]
      (let
        [v : i64 (ipa-pack-param-var params p)]
        (when
          (and (>= v 0) (< v vars))
          (if (= (array-ref def-blk v) -3)
            (set! (array-ref def-blk v) -1)
            (set! (array-ref def-blk v) -2)))))
    (match blocks
      [(Array seq)
        (for [b (iterator.range 0 seq.len)]
          (match (ir.compiler-ir-block-seq-borrow seq b)
            [(Block _ instrs)
              (for [i (iterator.range 0 instrs.len)]
                (let
                  [instr (ir.compiler-ir-instr-seq-borrow instrs i)]
                  [dst : i64 (ir.compiler-ir-instr-dst instr)]
                  (when
                    (and (>= dst 0) (< dst vars))
                    (if (= (array-ref def-blk dst) -3)
                      (set! (array-ref def-blk dst) b)
                      (set! (array-ref def-blk dst) -2)))
                  (match instr
                    [(AddrOf _ src _)
                      (when
                        (and (>= src 0) (< src vars))
                        (set! (array-ref def-blk src) -2))]
                    [_ unit])))]))])
    def-blk))

;; Whether `arg` is invariant and available at `target-blk` (for `param-kind`).
;; Note: 2-word fat-refs must be SSA Vars so `Word 0/1` extraction is valid.
(define (ipa-arg-available-at?
  [cfg : (& IpaCfg)]
  [def-blk : (& (__tl_dyn-array i64))]
  [vars : i64]
  [arg : (& ir.CompilerIrValue)]
  [param-kind : i64]
  [target-blk : i64]) : bool
  (match arg
    [(Var v)
      (when (or (< v 0) (>= v vars)) (return false))
      (let
        [d : i64 (array-ref def-blk v)]
        (cond
          [(= d -1) true]
          [(< d 0) false]
          [else (ipa-cfg-dominates? (& cfg.idom) (& cfg.rpo-pos) d target-blk)]))]
    [_ (and (= param-kind 1) (ipa-pack-const-value? arg))]))

(define (ipa-arg-entry-invariant?
  [def-blk : (& (__tl_dyn-array i64))]
  [vars : i64]
  [arg : (& ir.CompilerIrValue)]
  [param-kind : i64]) : bool
  (match arg
    [(Var v)
      (when (or (< v 0) (>= v vars)) (return false))
      (let
        [d : i64 (array-ref def-blk v)]
        (or (= d -1) (= d 0)))]
    [_ (and (= param-kind 1) (ipa-pack-const-value? arg))]))

;; Choose the outermost safe store placement block for a call site at `b` with
;; `pack-mask` on `callee-params`:
;;   - Entry block 0 if all packed args are entry-invariant and block 0 is not
;;     in any loop;
;;   - Otherwise, the outermost loop L enclosing `b` whose verified single
;;     dominating preheader P satisfies dominance for all packed args (and P is
;;     not inside L);
;;   - Returns -1 if no safe placement exists.
(define (ipa-choose-caller-store-block
  [type-segment-bases : i64]
  [cfg : (& IpaCfg)]
  [loops : (& IpaLoops)]
  [def-blk : (& (__tl_dyn-array i64))]
  [caller-vars : i64]
  [call-blk : i64]
  [args : (& ir.CompilerIrCallArgs)]
  [callee-params : (& ir.CompilerIrParamSeq)]
  [pack-mask : i64]) : i64
  (let
    [lin : i64 (array-ref loops.innermost call-blk)]
    (when (< lin 0) (return -1))
    ;; Check entry-invariant fast path first (when block 0 is not in any loop).
    (when
      (< (array-ref loops.innermost 0) 0)
      (let
        [all-entry? : bool true]
        (for [p (iterator.range 0 callee-params.len)]
          (when
            (ipa-mask-has? pack-mask p)
            (let
              [kind : i64
                (match (ir.compiler-ir-param-seq-borrow callee-params p)
                  [(Param _ ty _) (ipa-pack-param-kind type-segment-bases ty)])]
              (unless
                (ipa-arg-entry-invariant?
                  def-blk
                  caller-vars
                  (ipa-pack-call-arg-borrow args p)
                  kind)
                (set! all-entry? false)
                (break)))))
        (when all-entry? (return 0))))
    ;; Walk enclosing loops from innermost to outermost, keeping the outermost
    ;; loop with a verified single dominating preheader where all args dominate.
    (let
      [cur : i64 lin]
      [best-pre : i64 -1]
      (while (>= cur 0)
        (let
          [pre : i64 (array-ref loops.preheader cur)]
          (when
            (and (>= pre 0) (not (ipa-loops-contains? loops cur pre)))
            (let
              [all-ok? : bool true]
              (for [p (iterator.range 0 callee-params.len)]
                (when
                  (ipa-mask-has? pack-mask p)
                  (let
                    [kind : i64
                      (match (ir.compiler-ir-param-seq-borrow callee-params p)
                        [(Param _ ty _)
                          (ipa-pack-param-kind type-segment-bases ty)])]
                    (unless
                      (ipa-arg-available-at?
                        cfg
                        def-blk
                        caller-vars
                        (ipa-pack-call-arg-borrow args p)
                        kind
                        pre)
                      (set! all-ok? false)
                      (break)))))
              (when all-ok? (set! best-pre pre)))))
        (set! cur (array-ref loops.parent cur)))
      best-pre)))

(define (ipa-analyze-loop-sites!
  [type-segment-bases : i64]
  [functions : (& ir.CompilerIrFunctionSeq)]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [eligible : (& (__tl_dyn-array bool))]
  [packable-mask : (& (__tl_dyn-array i64))]
  [plan : (&mut IpaPackPlan)]) : unit
  (let
    [n : i64 functions.len]
    [sites : (__tl_dyn-array IpaLoopSite) (__tl_make-array IpaLoopSite 16)]
    [site-count : i64 0]
    (for [c (iterator.range 0 n)]
      (match (ir.compiler-ir-function-seq-borrow functions c)
        [(Function _ c-params _ c-vars c-blocks _ _)
          (when
            (=
              (ipa-caller-has-tailcall-or-candidate?
                c-blocks
                fn-id-to-idx
                eligible
                c)
              1)
            (let
              [cfg : IpaCfg (ipa-cfg-build c-blocks)]
              [loops : IpaLoops (ipa-loops-build (& cfg))]
              (when
                (> loops.loop-count 0)
                (let
                  [has-child-loop : (__tl_dyn-array bool)
                    (ipa-loops-build-has-child (& loops))]
                  [def-blk : (__tl_dyn-array i64)
                    (ipa-build-def-blocks c-params c-vars c-blocks)]
                  (match c-blocks
                    [(Array seq)
                      (for [b (iterator.range 0 seq.len)]
                        (let
                          [lin : i64 (array-ref loops.innermost b)]
                          (when
                            (>= lin 0)
                            (match (ir.compiler-ir-block-seq-borrow seq b)
                              [(Block _ instrs)
                                (for [i (iterator.range 0 instrs.len)]
                                  (match (ir.compiler-ir-instr-seq-borrow
                                    instrs
                                    i)
                                    [(Call _ cname args _)
                                      (when
                                        (ipa-pack-call-args-non-sret? args)
                                        (let
                                          [f : i64
                                            (ipa_i64_map.get-value-or
                                              fn-id-to-idx
                                              (ir.compiler-ir-symbol-id cname)
                                              -1)]
                                          (when
                                            (and
                                              (>= f 0)
                                              (!= f c)
                                              (array-ref eligible f)
                                              (=
                                                (array-ref plan.fn-kind f)
                                                ipa-pack-kind-none))
                                            (match (ir.compiler-ir-function-seq-borrow
                                              functions
                                              f)
                                              [(Function _ f-params _ _ _ _ _)
                                                (when
                                                  (=
                                                    (ir.compiler-ir-call-args-count
                                                      args)
                                                    f-params.len)
                                                  (let
                                                    [pmask : i64
                                                      (array-ref
                                                        packable-mask
                                                        f)]
                                                    [total-gp : i64
                                                      (ipa-pack-function-gp-words
                                                        type-segment-bases
                                                        f-params)]
                                                    ;; Compute innermost-loop invariant words as baseline,
                                                    ;; then walk outward and prefer an outer loop (or entry)
                                                    ;; only when it still packs at least half as many words
                                                    ;; or brings remaining GP args within register budget (<=6).
                                                    [best-inv : i64 0]
                                                    [inner-words : i64 0]
                                                    [cur-l : i64 lin]
                                                    (while (>= cur-l 0)
                                                      (let
                                                        [pre : i64
                                                          (array-ref
                                                            loops.preheader
                                                            cur-l)]
                                                        (when
                                                          (and
                                                            (>= pre 0)
                                                            (not
                                                              (ipa-loops-contains?
                                                                (& loops)
                                                                cur-l
                                                                pre)))
                                                          (let
                                                            [linv : i64 0]
                                                            (for [p
                                                              (iterator.range
                                                                0
                                                                f-params.len)]
                                                              (when
                                                                (ipa-mask-has?
                                                                  pmask
                                                                  p)
                                                                (let
                                                                  [kind : i64
                                                                    (match (ir.compiler-ir-param-seq-borrow
                                                                      f-params
                                                                      p)
                                                                      [(Param
                                                                          _
                                                                          ty
                                                                          _)
                                                                        (ipa-pack-param-kind
                                                                          type-segment-bases
                                                                          ty)])]
                                                                  (when
                                                                    (ipa-arg-available-at?
                                                                      (& cfg)
                                                                      (&
                                                                        def-blk)
                                                                      c-vars
                                                                      (ipa-pack-call-arg-borrow
                                                                        args
                                                                        p)
                                                                      kind
                                                                      pre)
                                                                    (set!
                                                                      linv
                                                                      (bit-or
                                                                        linv
                                                                        (ipa-mask-bit
                                                                          p)))))))
                                                            (let
                                                              [lw : i64
                                                                (ipa-pack-mask-words
                                                                  type-segment-bases
                                                                  f-params
                                                                  linv)]
                                                              [lgp : i64
                                                                (ipa-pack-mask-gp-words
                                                                  type-segment-bases
                                                                  f-params
                                                                  linv)]
                                                              (when
                                                                (and
                                                                  (>=
                                                                    lw
                                                                    ipa-pack-min-packed-words)
                                                                  (>= lgp 2))
                                                                (if (=
                                                                  inner-words
                                                                  0)
                                                                  (begin
                                                                    (set!
                                                                      inner-words
                                                                      lw)
                                                                    (set!
                                                                      best-inv
                                                                      linv))
                                                                  (when
                                                                    (or
                                                                      (<=
                                                                        (+
                                                                          (-
                                                                            total-gp
                                                                            lgp)
                                                                          1)
                                                                        6)
                                                                      (>=
                                                                        (* lw 2)
                                                                        inner-words))
                                                                    (set!
                                                                      best-inv
                                                                      linv))))))))
                                                      (set!
                                                        cur-l
                                                        (array-ref
                                                          loops.parent
                                                          cur-l)))
                                                    ;; Also check entry-invariant (outside all loops).
                                                    (when
                                                      (<
                                                        (array-ref
                                                          loops.innermost
                                                          0)
                                                        0)
                                                      (let
                                                        [einv : i64 0]
                                                        (for [p
                                                          (iterator.range
                                                            0
                                                            f-params.len)]
                                                          (when
                                                            (ipa-mask-has?
                                                              pmask
                                                              p)
                                                            (let
                                                              [kind : i64
                                                                (match (ir.compiler-ir-param-seq-borrow
                                                                  f-params
                                                                  p)
                                                                  [(Param
                                                                      _
                                                                      ty
                                                                      _)
                                                                    (ipa-pack-param-kind
                                                                      type-segment-bases
                                                                      ty)])]
                                                              (when
                                                                (ipa-arg-entry-invariant?
                                                                  (& def-blk)
                                                                  c-vars
                                                                  (ipa-pack-call-arg-borrow
                                                                    args
                                                                    p)
                                                                  kind)
                                                                (set!
                                                                  einv
                                                                  (bit-or
                                                                    einv
                                                                    (ipa-mask-bit
                                                                      p)))))))
                                                        (let
                                                          [ew : i64
                                                            (ipa-pack-mask-words
                                                              type-segment-bases
                                                              f-params
                                                              einv)]
                                                          [egp : i64
                                                            (ipa-pack-mask-gp-words
                                                              type-segment-bases
                                                              f-params
                                                              einv)]
                                                          (when
                                                            (and
                                                              (>=
                                                                ew
                                                                ipa-pack-min-packed-words)
                                                              (>= egp 2)
                                                              (or
                                                                (=
                                                                  inner-words
                                                                  0)
                                                                (<=
                                                                  (+
                                                                    (-
                                                                      total-gp
                                                                      egp)
                                                                    1)
                                                                  6)
                                                                (>=
                                                                  (* ew 2)
                                                                  inner-words)))
                                                            (set! best-inv einv)))))
                                                    (when
                                                      (and
                                                        (!= best-inv 0)
                                                        (or
                                                          (not
                                                            (array-ref
                                                              has-child-loop
                                                              lin))
                                                          (>=
                                                            (ipa-pack-mask-words
                                                              type-segment-bases
                                                              f-params
                                                              best-inv)
                                                            ipa-pack-outer-loop-min-words)))
                                                      (when
                                                        (>=
                                                          site-count
                                                          (array-length sites))
                                                        (let
                                                          [grown : (__tl_dyn-array
                                                            IpaLoopSite)
                                                            (__tl_make-array
                                                              IpaLoopSite
                                                              (*
                                                                (array-length
                                                                  sites)
                                                                2))]
                                                          (for [k
                                                            (iterator.range
                                                              0
                                                              site-count)]
                                                            (set!
                                                              (array-ref
                                                                grown
                                                                k)
                                                              (array-ref
                                                                sites
                                                                k)))
                                                          (set! sites grown)))
                                                      (set!
                                                        (array-ref
                                                          sites
                                                          site-count)
                                                        (IpaLoopSite
                                                          c
                                                          b
                                                          i
                                                          f
                                                          best-inv))
                                                      (+= site-count 1))))]))))]
                                    [_ unit]))]))))])))))]))
    (when (= site-count 0) (return unit))
    ;; For each eligible non-SCC callee with >=1 recorded in-loop site, pick
    ;; the intersection mask (when >=3 words) or the highest-scoring site mask.
    (let
      [dummy-scc : (__tl_dyn-array i64) (__tl_make-array i64 0)]
      (for [f (iterator.range 0 n)]
        (when
          (and
            (array-ref eligible f)
            (= (array-ref plan.fn-kind f) ipa-pack-kind-none))
          (let
            [f-sites : i64 0]
            [inter-mask : i64 -1]
            (for [s (iterator.range 0 site-count)]
              (let
                [st (& (array-ref sites s))]
                (when
                  (= st.callee f)
                  (if (= f-sites 0)
                    (set! inter-mask st.inv-mask)
                    (set! inter-mask (bit-and inter-mask st.inv-mask)))
                  (+= f-sites 1))))
            (when
              (> f-sites 0)
              (match (ir.compiler-ir-function-seq-borrow functions f)
                [(Function _ f-params _ f-vars f-blocks _ _)
                  (let
                    [chosen : i64 0]
                    (if (and
                      (>=
                        (ipa-pack-mask-words
                          type-segment-bases
                          f-params
                          inter-mask)
                        ipa-pack-min-packed-words)
                      (>=
                        (ipa-pack-mask-gp-words
                          type-segment-bases
                          f-params
                          inter-mask)
                        2))
                      (set! chosen inter-mask)
                      (let
                        [best-score : i64 0]
                        (for [s (iterator.range 0 site-count)]
                          (let
                            [st (& (array-ref sites s))]
                            (when
                              (= st.callee f)
                              (let
                                [cand : i64 st.inv-mask]
                                [cw : i64
                                  (ipa-pack-mask-words
                                    type-segment-bases
                                    f-params
                                    cand)]
                                [matches : i64 0]
                                (for [s2 (iterator.range 0 site-count)]
                                  (let
                                    [st2 (& (array-ref sites s2))]
                                    (when
                                      (and
                                        (= st2.callee f)
                                        (= (bit-and st2.inv-mask cand) cand))
                                      (+= matches 1))))
                                (let
                                  [score : i64 (* matches cw)]
                                  (when
                                    (> score best-score)
                                    (set! best-score score)
                                    (set! chosen cand)))))))))
                    (when
                      (!= chosen 0)
                      (let
                        [puses : IpaParamUses
                          (ipa-scan-param-uses
                            f-params
                            f-vars
                            f-blocks
                            -1
                            fn-id-to-idx
                            (& dummy-scc))]
                        [slot : i64 0]
                        [base : i64 (* f ipa-pack-max-params)]
                        (for [p (iterator.range 0 f-params.len)]
                          (when
                            (ipa-mask-has? chosen p)
                            (let
                              [kind : i64
                                (match (ir.compiler-ir-param-seq-borrow
                                  f-params
                                  p)
                                  [(Param _ ty _)
                                    (ipa-pack-param-kind type-segment-bases ty)])]
                              (cond
                                [(= kind 1)
                                  (when
                                    (array-ref puses.use-any p)
                                    (set!
                                      (array-ref plan.param-slot0 (+ base p))
                                      slot)
                                    (+= slot 1))]
                                [(= kind 2)
                                  (let
                                    [wonly? : bool
                                      (not (array-ref puses.non-word-used p))]
                                    (set!
                                      (array-ref
                                        plan.param-word-only
                                        (+ base p))
                                      wonly?)
                                    (if wonly?
                                      (begin
                                        (when
                                          (array-ref puses.word0-used p)
                                          (set!
                                            (array-ref
                                              plan.param-slot0
                                              (+ base p))
                                            slot)
                                          (+= slot 1))
                                        (when
                                          (array-ref puses.word1-used p)
                                          (set!
                                            (array-ref
                                              plan.param-slot1
                                              (+ base p))
                                            slot)
                                          (+= slot 1)))
                                      (when
                                        (array-ref puses.use-any p)
                                        (set!
                                          (array-ref
                                            plan.param-slot0
                                            (+ base p))
                                          slot)
                                        (+= slot 1)
                                        (set!
                                          (array-ref
                                            plan.param-slot1
                                            (+ base p))
                                          slot)
                                        (+= slot 1))))]
                                [else unit]))))
                        (when
                          (and (>= slot 1) (<= slot ipa-pack-max-slots))
                          (set! (array-ref plan.fn-kind f) ipa-pack-kind-loop)
                          (set! (array-ref plan.fn-mask f) chosen)
                          (set! (array-ref plan.fn-scc f) -1)
                          (set! (array-ref plan.fn-slot-count f) slot)
                          (+= plan.packed-count 1)))))]))))))))

;; ---------------------------------------------------------------------------
;; Phase 3: Build F__ipa_pack clones (with NCD-outside-loops unpack) & wrappers
;; ---------------------------------------------------------------------------
(define (ipa-mint-clone-symbol
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [orig-sym : i64]) : i64
  (let
    [base : String
      (str_cat.str-cat (ir.compiler-ir-symbol-text orig-sym) "__ipa_pack")]
    [cand : i64 (ir.compiler-ir-symbol-mint! (& base))]
    (when
      (<
        (ipa_i64_map.get-value-or
          fn-id-to-idx
          (ir.compiler-ir-symbol-id cand)
          -1)
        0)
      (return cand))
    (let
      [suffix : i64 1]
      (while true
        (let
          [alt : String
            (str_cat.str-cat
              (string.copy (& base))
              "_"
              (string.int->string suffix))]
          [sym : i64 (ir.compiler-ir-symbol-mint! (& alt))]
          (when
            (<
              (ipa_i64_map.get-value-or
                fn-id-to-idx
                (ir.compiler-ir-symbol-id sym)
                -1)
              0)
            (return sym)))
        (+= suffix 1)))
    cand))

;; Ensure entry block 0 has 0 incoming CFG predecessors so it is never a loop
;; header and unpack lifting always terminates outside all loops.
(define (ipa-ensure-entry-no-preds [blocks : ir.CompilerIrBlockList]) : ir.CompilerIrBlockList
  (match (& blocks)
    [(Array seq)
      (when (<= seq.len 0) (return blocks))
      (let
        [entry-lbl : i64
          (match (ir.compiler-ir-block-seq-borrow seq 0)
            [(Block lbl _) lbl])]
        [has-pred? : bool false]
        [labels : ipa_i64_map.Map
          (ipa_i64_map.with-capacity (+ (* seq.len 2) 1))]
        (for [b (iterator.range 0 seq.len)]
          (match (ir.compiler-ir-block-seq-borrow seq b)
            [(Block lbl instrs)
              (ipa_i64_map.insert-ref! (&mut labels) lbl 1)
              (when
                (> instrs.len 0)
                (match (ir.compiler-ir-instr-seq-borrow instrs (- instrs.len 1))
                  [(Jump dst) (when (= dst entry-lbl) (set! has-pred? true))]
                  [(or (Branch _ t f) (TotalEnumBranch _ t f))
                    (when
                      (or (= t entry-lbl) (= f entry-lbl))
                      (set! has-pred? true))]
                  [(or (Switch _ def cases _) (TotalEnumSwitch _ def cases _ _))
                    (when (= def entry-lbl) (set! has-pred? true))
                    (for [c (iterator.range 0 cases.len)]
                      (match (ir.compiler-ir-switch-case-seq-borrow cases c)
                        [(Case _ tgt)
                          (when (= tgt entry-lbl) (set! has-pred? true))]))]
                  [_ unit]))]))
        (unless has-pred? (return blocks))
        (let
          [pre-str : String
            (str_cat.str-cat
              (ir.compiler-ir-label-text entry-lbl)
              "__ipa_entry")]
          [pre-lbl : i64 (ir.compiler-ir-label (& pre-str))]
          [k : i64 1]
          (while (ipa_i64_map.contains? (& labels) pre-lbl)
            (set!
              pre-lbl
              (ir.compiler-ir-label
                (&
                  (str_cat.str-cat
                    (string.copy (& pre-str))
                    "_"
                    (string.int->string k)))))
            (+= k 1))
          (let
            [out : ir.CompilerIrBlockBuilder
              (ir.compiler-ir-block-builder-with-capacity (+ seq.len 1))]
            (ir.compiler-ir-block-builder-push!
              (&mut out)
              (ir.CompilerIrBlock.Block
                pre-lbl
                (ir.compiler-ir-instr-seq1 (ir.CompilerIrInstr.Jump entry-lbl))))
            (for [b (iterator.range 0 seq.len)]
              (ir.compiler-ir-block-builder-push!
                (&mut out)
                (ir.compiler-ir-block-seq-ref seq b)))
            (ir.compiler-ir-block-builder-to-list out))))]))

;; Rewrite intra-SCC direct calls inside an SCC clone to call `G__ipa_pack(ctx,
;; varying...)`.
(define (ipa-rewrite-intra-scc-blocks
  [functions : (& functions ir.CompilerIrFunctionSeq)]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [plan : (& IpaPackPlan)]
  [scc-id : i64]
  [ctx-var : i64]
  [blocks : (& blocks ir.CompilerIrBlockList)]) : ir.CompilerIrBlockList
  (match blocks
    [(Array seq)
      (let
        [out-blocks : ir.CompilerIrBlockBuilder
          (ir.compiler-ir-block-builder-with-capacity seq.len)]
        (for [b (iterator.range 0 seq.len)]
          (match (ir.compiler-ir-block-seq-borrow seq b)
            [(Block lbl instrs)
              (let
                [out-instrs : ir.CompilerIrInstrBuilder
                  (ir.compiler-ir-instr-builder-with-capacity instrs.len)]
                (for [i (iterator.range 0 instrs.len)]
                  (let
                    [instr (ir.compiler-ir-instr-seq-borrow instrs i)]
                    [rewrote? : bool false]
                    (match instr
                      [(Call dst cname args call-ty)
                        (when
                          (ipa-pack-call-args-non-sret? args)
                          (let
                            [g : i64
                              (ipa_i64_map.get-value-or
                                fn-id-to-idx
                                (ir.compiler-ir-symbol-id cname)
                                -1)]
                            (when
                              (and
                                (>= g 0)
                                (= (array-ref plan.fn-kind g) ipa-pack-kind-scc)
                                (= (array-ref plan.fn-scc g) scc-id))
                              (let
                                [gmask : i64 (array-ref plan.fn-mask g)]
                                [nargs : i64
                                  (ir.compiler-ir-call-args-count args)]
                                [vb : ir.CompilerIrValueBuilder
                                  (ir.compiler-ir-value-builder-with-capacity
                                    (+ nargs 1))]
                                (ir.compiler-ir-value-builder-push!
                                  (&mut vb)
                                  (ir.CompilerIrValue.Var ctx-var))
                                (for [p (iterator.range 0 nargs)]
                                  (unless
                                    (ipa-mask-has? gmask p)
                                    (ir.compiler-ir-value-builder-push!
                                      (&mut vb)
                                      (ir.compiler-ir-clone-value
                                        (ipa-pack-call-arg-borrow args p)))))
                                (let
                                  [vseq : ir.CompilerIrValueSeq
                                    (ir.compiler-ir-value-builder-to-seq vb)]
                                  (ir.compiler-ir-instr-builder-push!
                                    (&mut out-instrs)
                                    (ir.CompilerIrInstr.Call
                                      dst
                                      (array-ref plan.fn-clone-sym g)
                                      (ir.compiler-ir-call-args-from-seq
                                        (& vseq))
                                      (ast.ty-node-persist call-ty)))
                                  (set! rewrote? true))))))]
                      [(TailCall cname args call-ty)
                        (when
                          (ipa-pack-call-args-non-sret? args)
                          (let
                            [g : i64
                              (ipa_i64_map.get-value-or
                                fn-id-to-idx
                                (ir.compiler-ir-symbol-id cname)
                                -1)]
                            (when
                              (and
                                (>= g 0)
                                (= (array-ref plan.fn-kind g) ipa-pack-kind-scc)
                                (= (array-ref plan.fn-scc g) scc-id))
                              (let
                                [gmask : i64 (array-ref plan.fn-mask g)]
                                [nargs : i64
                                  (ir.compiler-ir-call-args-count args)]
                                [vb : ir.CompilerIrValueBuilder
                                  (ir.compiler-ir-value-builder-with-capacity
                                    (+ nargs 1))]
                                (ir.compiler-ir-value-builder-push!
                                  (&mut vb)
                                  (ir.CompilerIrValue.Var ctx-var))
                                (for [p (iterator.range 0 nargs)]
                                  (unless
                                    (ipa-mask-has? gmask p)
                                    (ir.compiler-ir-value-builder-push!
                                      (&mut vb)
                                      (ir.compiler-ir-clone-value
                                        (ipa-pack-call-arg-borrow args p)))))
                                (let
                                  [vseq : ir.CompilerIrValueSeq
                                    (ir.compiler-ir-value-builder-to-seq vb)]
                                  (ir.compiler-ir-instr-builder-push!
                                    (&mut out-instrs)
                                    (ir.CompilerIrInstr.TailCall
                                      (array-ref plan.fn-clone-sym g)
                                      (ir.compiler-ir-call-args-from-seq
                                        (& vseq))
                                      (ast.ty-node-persist call-ty)))
                                  (set! rewrote? true))))))]
                      [_ unit])
                    (unless
                      rewrote?
                      (ir.compiler-ir-instr-builder-push!
                        (&mut out-instrs)
                        (ir.compiler-ir-instr-seq-ref instrs i)))))
                (ir.compiler-ir-block-builder-push!
                  (&mut out-blocks)
                  (ir.CompilerIrBlock.Block
                    lbl
                    (ir.compiler-ir-instr-builder-to-seq out-instrs))))]))
        (ir.compiler-ir-block-builder-to-list out-blocks))]))

(define (ipa-ncd-add [cfg : (& IpaCfg)] [cur : i64] [use-blk : i64]) : i64
  (if (or (< use-blk 0) (< (array-ref cfg.rpo-pos use-blk) 0))
    0
    (if (< cur 0)
      use-blk
      (ipa-cfg-intersect (& cfg.idom) (& cfg.rpo-pos) cur use-blk))))

;; Lift block `place` out of every enclosing loop via `idom[header(L)]`.
;; Entry block 0 is guaranteed to have 0 predecessors, so lifting always
;; terminates at a block strictly dominating `place` and outside every loop.
(define (ipa-lift-out-of-loops
  [cfg : (& IpaCfg)]
  [loops : (& IpaLoops)]
  [place : i64]) : i64
  (let
    [cur : i64 place]
    [steps : i64 0]
    (while (and
      (> cur 0)
      (>= (array-ref loops.innermost cur) 0)
      (< steps cfg.bcount))
      (let
        [l : i64 (array-ref loops.innermost cur)]
        [h : i64 (array-ref loops.header l)]
        [next : i64 (array-ref cfg.idom h)]
        (if (or (< next 0) (= next cur))
          (set! cur 0)
          (set! cur next)))
      (+= steps 1))
    cur))

(define (ipa-instr-is-call? [instr : (& ir.CompilerIrInstr)]) : bool
  (match instr
    [(or (Call _ _ _ _) (CallIndirect _) (CallIndirectC _)
         (CallCAbiStoreResult _) (CallIndirectCAbiStoreResult _) (SpmdCall _)
         (Syscall _ _))
      true]
    [_ false]))

(define (ipa-rewrite-instr-vars
  [rw : (&mut ir.CompilerIrInstrRewrite)]
  [global-subst : (& (__tl_dyn-array i64))]
  [var-to-p : (& (__tl_dyn-array i64))]
  [blk-mat : (& (__tl_dyn-array i64))]
  [vars : i64]
  [use-blk-mat? : bool]
  [instr : ir.CompilerIrInstr]) : ir.CompilerIrInstr
  (match (& instr)
    [(AddrOf _ _ _) instr]
    [_
      (ir.compiler-ir-instr-rewrite-begin! rw (& instr))
      (for [u (iterator.range 0 rw.uses.len)]
        (let
          [use : ir.CompilerIrUse (ir.compiler-ir-instr-rewrite-use-at rw u)]
          (when
            (and
              (= use.kind (ir.CompilerIrUseKind.VarUse))
              (>= use.id 0)
              (< use.id vars))
            (let
              [rep : i64 (array-ref global-subst use.id)]
              (if (>= rep 0)
                (ir.compiler-ir-instr-rewrite-use!
                  rw
                  u
                  (ir.CompilerIrValue.Var rep))
                (when
                  use-blk-mat?
                  (let
                    [p : i64 (array-ref var-to-p use.id)]
                    (when
                      (>= p 0)
                      (let
                        [mv : i64 (array-ref blk-mat p)]
                        (when
                          (>= mv 0)
                          (ir.compiler-ir-instr-rewrite-use!
                            rw
                            u
                            (ir.CompilerIrValue.Var mv))))))))))))
      (ir.compiler-ir-instr-rewrite-finish rw instr)]))

(define (ipa-remap-instr-all-vars
  [rw : (&mut ir.CompilerIrInstrRewrite)]
  [vmap : (& (__tl_dyn-array i64))]
  [old-vars : i64]
  [instr : ir.CompilerIrInstr]) : ir.CompilerIrInstr
  (match (& instr)
    [(AddrOf dst src words)
      (let
        [ndst : i64
          (if (and (>= dst 0) (< dst old-vars))
            (array-ref vmap dst)
            dst)]
        [nsrc : i64
          (if (and (>= src 0) (< src old-vars))
            (array-ref vmap src)
            src)]
        (ir.CompilerIrInstr.AddrOf ndst nsrc words))]
    [_
      (ir.compiler-ir-instr-rewrite-begin! rw (& instr))
      (let
        [dst : i64 (ir.compiler-ir-instr-dst (& instr))]
        (when
          (and (>= dst 0) (< dst old-vars))
          (let
            [ndst : i64 (array-ref vmap dst)]
            (when (!= ndst dst) (ir.compiler-ir-instr-rewrite-def! rw ndst)))))
      (for [u (iterator.range 0 rw.uses.len)]
        (let
          [use : ir.CompilerIrUse (ir.compiler-ir-instr-rewrite-use-at rw u)]
          (when
            (and
              (= use.kind (ir.CompilerIrUseKind.VarUse))
              (>= use.id 0)
              (< use.id old-vars))
            (let
              [rep : i64 (array-ref vmap use.id)]
              (when
                (>= rep 0)
                (ir.compiler-ir-instr-rewrite-use!
                  rw
                  u
                  (ir.CompilerIrValue.Var rep)))))))
      (ir.compiler-ir-instr-rewrite-finish rw instr)]))

(define (ipa-remap-blocks-vars
  [vmap : (& (__tl_dyn-array i64))]
  [old-vars : i64]
  [blocks : (& blocks ir.CompilerIrBlockList)]) : ir.CompilerIrBlockList
  (match blocks
    [(Array seq)
      (let
        [out-blocks : ir.CompilerIrBlockBuilder
          (ir.compiler-ir-block-builder-with-capacity seq.len)]
        [rw : ir.CompilerIrInstrRewrite (ir.compiler-ir-instr-rewrite-new)]
        (for [b (iterator.range 0 seq.len)]
          (match (ir.compiler-ir-block-seq-borrow seq b)
            [(Block lbl instrs)
              (let
                [out-instrs : ir.CompilerIrInstrBuilder
                  (ir.compiler-ir-instr-builder-with-capacity instrs.len)]
                (for [i (iterator.range 0 instrs.len)]
                  (ir.compiler-ir-instr-builder-push!
                    (&mut out-instrs)
                    (ipa-remap-instr-all-vars
                      (&mut rw)
                      vmap
                      old-vars
                      (ir.compiler-ir-instr-seq-ref instrs i))))
                (ir.compiler-ir-block-builder-push!
                  (&mut out-blocks)
                  (ir.CompilerIrBlock.Block
                    lbl
                    (ir.compiler-ir-instr-builder-to-seq out-instrs))))]))
        (ir.compiler-ir-block-builder-to-list out-blocks))]))

(define (ipa-build-packed-clone
  [pools : ast.AstNodePoolContext]
  [type-segment-bases : i64]
  [functions : (& functions ir.CompilerIrFunctionSeq)]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [plan : (& IpaPackPlan)]
  [f : i64]) : ir.CompilerIrFunction
  (match (ir.compiler-ir-function-seq-borrow functions f)
    [(Function _ params ret orig-vars blocks abi cold?)
      (let
        [mask : i64 (array-ref plan.fn-mask f)]
        [scc-id : i64 (array-ref plan.fn-scc f)]
        [slot-count : i64 (array-ref plan.fn-slot-count f)]
        [clone-sym : i64 (array-ref plan.fn-clone-sym f)]
        [arr-ty : ast.AstType
          (ast.ast-ty-array-with-pools pools (& (ast.AstType.U64)) slot-count)]
        [ctx-ty : ast.AstType (ast.ast-ty-ref-with-pools pools 0 (& arr-ty))]
        ;; Keep parameter var IDs strictly contiguous 0..k-1 (`$__ipa_ctx` at 0,
        ;; varying params at 1..k-1) and shift all non-varying-param vars by +k
        ;; so contiguous Alloc+AddrOf runs remain intact and stack-slot coloring
        ;; keeps param-floor == k with zero gaps or frame bloat.
        [new-np : i64 1]
        [_count-varying : unit
          (for [p (iterator.range 0 params.len)]
            (unless (ipa-mask-has? mask p) (+= new-np 1)))]
        [vmap : (__tl_dyn-array i64) (__tl_make-array i64 (+ orig-vars 1))]
        [_init-vmap : unit
          (for [i (iterator.range 0 (+ orig-vars 1))]
            (set! (array-ref vmap i) -1))]
        [ctx-var : i64 0]
        [vars : i64 (+ orig-vars new-np)]
        [next-var : i64 vars]
        [pb : ir.CompilerIrParamBuilder
          (ir.compiler-ir-param-builder-with-capacity new-np)]
        [_push-ctx : unit
          (ir.compiler-ir-param-builder-push!
            (&mut pb)
            (ir.CompilerIrParam.Param "$__ipa_ctx" ctx-ty ctx-var))]
        [_push-varying : unit
          (let
            [next-pvar : i64 1]
            (for [p (iterator.range 0 params.len)]
              (unless
                (ipa-mask-has? mask p)
                (match (ir.compiler-ir-param-seq-borrow params p)
                  [(Param pname pty pvar)
                    (when
                      (and (>= pvar 0) (< pvar orig-vars))
                      (set! (array-ref vmap pvar) next-pvar))
                    (ir.compiler-ir-param-builder-push!
                      (&mut pb)
                      (ir.CompilerIrParam.Param
                        (string.copy pname)
                        (ast.ty-node-persist pty)
                        next-pvar))
                    (+= next-pvar 1)]))))]
        [_fill-rest-vmap : unit
          (for [v (iterator.range 0 orig-vars)]
            (when
              (< (array-ref vmap v) 0)
              (set! (array-ref vmap v) (+ v new-np))))]
        [new-params : ir.CompilerIrParamSeq
          (ir.compiler-ir-param-builder-to-seq pb)]
        [remapped-blocks : ir.CompilerIrBlockList
          (ipa-remap-blocks-vars (& vmap) orig-vars blocks)]
        ;; Rewrite intra-SCC calls first, then ensure entry has no predecessors.
        [step1 : ir.CompilerIrBlockList
          (if (>= scc-id 0)
            (ipa-rewrite-intra-scc-blocks
              functions
              fn-id-to-idx
              plan
              scc-id
              ctx-var
              (& remapped-blocks))
            remapped-blocks)]
        [body : ir.CompilerIrBlockList (ipa-ensure-entry-no-preds step1)]
        [cfg : IpaCfg (ipa-cfg-build (& body))]
        [loops : IpaLoops (ipa-loops-build (& cfg))]
        ;; Compute call presence per function/loop plus NCD-outside-loops
        ;; placement and call-aware rematerialization decisions.
        [np : i64 params.len]
        [var-to-p : (__tl_dyn-array i64) (__tl_make-array i64 (+ vars 1))]
        [addr-taken : (__tl_dyn-array bool) (__tl_make-array bool (+ vars 1))]
        [loop-has-call : (__tl_dyn-array bool)
          (__tl_make-array bool (+ loops.loop-count 1))]
        [has-call-in-fn? : bool false]
        [place-main : (__tl_dyn-array i64) (__tl_make-array i64 np)]
        [place-w0 : (__tl_dyn-array i64) (__tl_make-array i64 np)]
        [place-w1 : (__tl_dyn-array i64) (__tl_make-array i64 np)]
        [in-cf-main : (__tl_dyn-array bool) (__tl_make-array bool np)]
        [in-cf-w0 : (__tl_dyn-array bool) (__tl_make-array bool np)]
        [in-cf-w1 : (__tl_dyn-array bool) (__tl_make-array bool np)]
        [in-loop-main : (__tl_dyn-array bool) (__tl_make-array bool np)]
        [in-loop-w0 : (__tl_dyn-array bool) (__tl_make-array bool np)]
        [in-loop-w1 : (__tl_dyn-array bool) (__tl_make-array bool np)]
        [has-phi-main : (__tl_dyn-array bool) (__tl_make-array bool np)]
        [remat-main : (__tl_dyn-array bool) (__tl_make-array bool np)]
        [w0-var : (__tl_dyn-array i64) (__tl_make-array i64 np)]
        [w1-var : (__tl_dyn-array i64) (__tl_make-array i64 np)]
        [global-subst : (__tl_dyn-array i64) (__tl_make-array i64 (+ vars 1))]
        [uses : ir.CompilerIrUseList (ir.compiler-ir-use-list-new)]
        (for [i (iterator.range 0 (+ vars 1))]
          (set! (array-ref var-to-p i) -1)
          (set! (array-ref global-subst i) -1))
        (for [p (iterator.range 0 np)]
          (set! (array-ref place-main p) -1)
          (set! (array-ref place-w0 p) -1)
          (set! (array-ref place-w1 p) -1)
          (set! (array-ref w0-var p) -1)
          (set! (array-ref w1-var p) -1)
          (when
            (ipa-mask-has? mask p)
            (let
              [old-pv : i64 (ipa-pack-param-var params p)]
              [pv : i64
                (if (and (>= old-pv 0) (< old-pv orig-vars))
                  (array-ref vmap old-pv)
                  -1)]
              (when
                (and (>= pv 0) (< pv vars))
                (set! (array-ref var-to-p pv) p)))))
        ;; Pass A: detect calls per loop and addr-taken vars.
        (match (& body)
          [(Array seq)
            (for [b (iterator.range 0 seq.len)]
              (match (ir.compiler-ir-block-seq-borrow seq b)
                [(Block _ instrs)
                  (for [i (iterator.range 0 instrs.len)]
                    (let
                      [instr (ir.compiler-ir-instr-seq-borrow instrs i)]
                      (when
                        (ipa-instr-is-call? instr)
                        (set! has-call-in-fn? true)
                        (let
                          [cur-l : i64 (array-ref loops.innermost b)]
                          (while (>= cur-l 0)
                            (set! (array-ref loop-has-call cur-l) true)
                            (set! cur-l (array-ref loops.parent cur-l)))))
                      (match instr
                        [(AddrOf _ src _)
                          (when
                            (and (>= src 0) (< src vars))
                            (set! (array-ref addr-taken src) true))]
                        [_ unit])))]))])
        ;; Pass B: scan effective use blocks (Phi inputs attribute use to pred).
        (match (& body)
          [(Array seq)
            (for [b (iterator.range 0 seq.len)]
              (let
                [b-lin : i64 (array-ref loops.innermost b)]
                [b-cf-loop? : bool
                  (and (>= b-lin 0) (not (array-ref loop-has-call b-lin)))]
                (match (ir.compiler-ir-block-seq-borrow seq b)
                  [(Block _ instrs)
                    (for [i (iterator.range 0 instrs.len)]
                      (let
                        [instr (ir.compiler-ir-instr-seq-borrow instrs i)]
                        (match instr
                          [(Phi _ inputs _)
                            (for [k (iterator.range 0 inputs.len)]
                              (let
                                [inp
                                  (ir.compiler-ir-phi-input-seq-borrow inputs k)]
                                (match (& inp.value)
                                  [(Var uvar)
                                    (when
                                      (and (>= uvar 0) (< uvar vars))
                                      (let
                                        [p : i64 (array-ref var-to-p uvar)]
                                        (when
                                          (>= p 0)
                                          (let
                                            [pred-b : i64
                                              (ipa_i64_map.get-value-or
                                                (& cfg.label-to-idx)
                                                inp.label
                                                -1)]
                                            (set!
                                              (array-ref has-phi-main p)
                                              true)
                                            (set!
                                              (array-ref place-main p)
                                              (ipa-ncd-add
                                                (& cfg)
                                                (array-ref place-main p)
                                                pred-b))))))]
                                  [_ unit])))]
                          [(Word _ (Var src) lane _)
                            (when
                              (and (>= src 0) (< src vars))
                              (let
                                [p : i64 (array-ref var-to-p src)]
                                (when
                                  (>= p 0)
                                  (if (ipa-plan-word-only? plan f p)
                                    (if (= lane 0)
                                      (begin
                                        (when
                                          (>= b-lin 0)
                                          (set! (array-ref in-loop-w0 p) true))
                                        (when
                                          b-cf-loop?
                                          (set! (array-ref in-cf-w0 p) true))
                                        (set!
                                          (array-ref place-w0 p)
                                          (ipa-ncd-add
                                            (& cfg)
                                            (array-ref place-w0 p)
                                            b)))
                                      (begin
                                        (when
                                          (>= b-lin 0)
                                          (set! (array-ref in-loop-w1 p) true))
                                        (when
                                          b-cf-loop?
                                          (set! (array-ref in-cf-w1 p) true))
                                        (set!
                                          (array-ref place-w1 p)
                                          (ipa-ncd-add
                                            (& cfg)
                                            (array-ref place-w1 p)
                                            b))))
                                    (begin
                                      (when
                                        (>= b-lin 0)
                                        (set! (array-ref in-loop-main p) true))
                                      (when
                                        b-cf-loop?
                                        (set! (array-ref in-cf-main p) true))
                                      (set!
                                        (array-ref place-main p)
                                        (ipa-ncd-add
                                          (& cfg)
                                          (array-ref place-main p)
                                          b)))))))]
                          [_
                            (set! uses.len 0)
                            (ir.compiler-ir-instr-uses-into! instr (&mut uses))
                            (for [u (& uses)]
                              (when
                                (and
                                  (= u.kind (ir.CompilerIrUseKind.VarUse))
                                  (>= u.id 0)
                                  (< u.id vars))
                                (let
                                  [p : i64 (array-ref var-to-p u.id)]
                                  (when
                                    (>= p 0)
                                    (when
                                      (>= b-lin 0)
                                      (set! (array-ref in-loop-main p) true))
                                    (when
                                      b-cf-loop?
                                      (set! (array-ref in-cf-main p) true))
                                    (set!
                                      (array-ref place-main p)
                                      (ipa-ncd-add
                                        (& cfg)
                                        (array-ref place-main p)
                                        b))))))])))])))])
        ;; Decide hoist vs rematerialize for each packed param/word.
        ;; Hoist when leaf fn, <=6 packed slots (fits in callee-saved regs once
        ;; `ctx` dies), used in a call-free loop, used in a loop of a non-SCC
        ;; loop-packed callee, or feeding a Phi; otherwise rematerialize locally
        ;; from immutable `ctx` so recursive prologues never spill across calls.
        (let
          [is-loop-kind? : bool
            (= (array-ref plan.fn-kind f) ipa-pack-kind-loop)]
          (for [p (iterator.range 0 np)]
            (when
              (ipa-mask-has? mask p)
              (when
                (>= (array-ref place-main p) 0)
                (if (or
                  (not has-call-in-fn?)
                  (<= slot-count 6)
                  (array-ref in-cf-main p)
                  (and is-loop-kind? (array-ref in-loop-main p))
                  (array-ref has-phi-main p))
                  (set!
                    (array-ref place-main p)
                    (ipa-lift-out-of-loops
                      (& cfg)
                      (& loops)
                      (array-ref place-main p)))
                  (begin
                    (set! (array-ref place-main p) -1)
                    (set! (array-ref remat-main p) true))))
              (when
                (>= (array-ref place-w0 p) 0)
                (if (or
                  (not has-call-in-fn?)
                  (<= slot-count 6)
                  (array-ref in-cf-w0 p)
                  (and is-loop-kind? (array-ref in-loop-w0 p)))
                  (begin
                    (set!
                      (array-ref place-w0 p)
                      (ipa-lift-out-of-loops
                        (& cfg)
                        (& loops)
                        (array-ref place-w0 p)))
                    (set! (array-ref w0-var p) next-var)
                    (+= next-var 1))
                  (set! (array-ref place-w0 p) -1)))
              (when
                (>= (array-ref place-w1 p) 0)
                (if (or
                  (not has-call-in-fn?)
                  (<= slot-count 6)
                  (array-ref in-cf-w1 p)
                  (and is-loop-kind? (array-ref in-loop-w1 p)))
                  (begin
                    (set!
                      (array-ref place-w1 p)
                      (ipa-lift-out-of-loops
                        (& cfg)
                        (& loops)
                        (array-ref place-w1 p)))
                    (set! (array-ref w1-var p) next-var)
                    (+= next-var 1))
                  (set! (array-ref place-w1 p) -1))))))
        ;; Record direct var substitutions for hoisted word-only `Word` dsts so
        ;; zero redundant `Mov`s are emitted.
        (match (& body)
          [(Array seq)
            (for [b (iterator.range 0 seq.len)]
              (match (ir.compiler-ir-block-seq-borrow seq b)
                [(Block _ instrs)
                  (for [i (iterator.range 0 instrs.len)]
                    (match (ir.compiler-ir-instr-seq-borrow instrs i)
                      [(Word dst (Var src) lane _)
                        (when
                          (and
                            (>= dst 0)
                            (< dst vars)
                            (not (array-ref addr-taken dst))
                            (>= src 0)
                            (< src vars))
                          (let
                            [p : i64 (array-ref var-to-p src)]
                            (when
                              (and (>= p 0) (ipa-plan-word-only? plan f p))
                              (let
                                [wv : i64
                                  (if (= lane 0)
                                    (array-ref w0-var p)
                                    (array-ref w1-var p))]
                                (when
                                  (>= wv 0)
                                  (set! (array-ref global-subst dst) wv))))))]
                      [_ unit]))]))])
        ;; Emit final blocks: insert hoisted unpacks at insert-pos(b), delete
        ;; substituted hoisted `Word`s, and rematerialize non-hoisted unpacks
        ;; right before use (resetting block cache after calls).
        (match (& body)
          [(Array seq)
            (let
              [out-blocks : ir.CompilerIrBlockBuilder
                (ir.compiler-ir-block-builder-with-capacity seq.len)]
              [rw : ir.CompilerIrInstrRewrite
                (ir.compiler-ir-instr-rewrite-new)]
              [blk-mat : (__tl_dyn-array i64) (__tl_make-array i64 np)]
              (for [b (iterator.range 0 seq.len)]
                (for [p (iterator.range 0 np)]
                  (set! (array-ref blk-mat p) -1))
                (match (ir.compiler-ir-block-seq-borrow seq b)
                  [(Block lbl instrs)
                    (let
                      [insert-pos : i64 0]
                      (while (< insert-pos instrs.len)
                        (match (ir.compiler-ir-instr-seq-borrow
                          instrs
                          insert-pos)
                          [(or (Phi _ _ _) (Alloc _ _) (AddrOf _ _ _))
                            (+= insert-pos 1)]
                          [_ (break)]))
                      (let
                        [out : ir.CompilerIrInstrBuilder
                          (ir.compiler-ir-instr-builder-with-capacity
                            (+ instrs.len 8))]
                        ;; 1. Keep leading Phis (applying global-subst to inputs)
                        ;;    and contiguous Alloc/AddrOf runs.
                        (for [i (iterator.range 0 insert-pos)]
                          (ir.compiler-ir-instr-builder-push!
                            (&mut out)
                            (ipa-rewrite-instr-vars
                              (&mut rw)
                              (& global-subst)
                              (& var-to-p)
                              (& blk-mat)
                              vars
                              false
                              (ir.compiler-ir-instr-seq-ref instrs i))))
                        ;; 2. Emit hoisted unpacks placed at block `b`.
                        (for [p (iterator.range 0 np)]
                          (when
                            (ipa-mask-has? mask p)
                            (let
                              [s0 : i64 (ipa-plan-slot0 plan f p)]
                              [s1 : i64 (ipa-plan-slot1 plan f p)]
                              [kind : i64
                                (match (ir.compiler-ir-param-seq-borrow
                                  params
                                  p)
                                  [(Param _ ty _)
                                    (ipa-pack-param-kind type-segment-bases ty)])]
                              (cond
                                [(= kind 1)
                                  (when
                                    (and
                                      (>= s0 0)
                                      (= (array-ref place-main p) b))
                                    (match (ir.compiler-ir-param-seq-borrow
                                      params
                                      p)
                                      [(Param _ pty old-pv)
                                        (let
                                          [pv : i64 (array-ref vmap old-pv)]
                                          [ptr-v : i64 next-var]
                                          (+= next-var 1)
                                          (ir.compiler-ir-instr-builder-push!
                                            (&mut out)
                                            (ir.CompilerIrInstr.Gep
                                              ptr-v
                                              (ir.CompilerIrValue.Var ctx-var)
                                              (ir.CompilerIrValue.I64 s0)
                                              (ast.AstType.U64)))
                                          (ir.compiler-ir-instr-builder-push!
                                            (&mut out)
                                            (ir.CompilerIrInstr.Load
                                              pv
                                              (ir.CompilerIrValue.Var ptr-v)
                                              (ast.ty-node-persist pty))))]))]
                                [(and (= kind 2) (ipa-plan-word-only? plan f p))
                                  (when
                                    (and
                                      (>= s0 0)
                                      (= (array-ref place-w0 p) b)
                                      (>= (array-ref w0-var p) 0))
                                    (let
                                      [ptr-v : i64 next-var]
                                      (+= next-var 1)
                                      (ir.compiler-ir-instr-builder-push!
                                        (&mut out)
                                        (ir.CompilerIrInstr.Gep
                                          ptr-v
                                          (ir.CompilerIrValue.Var ctx-var)
                                          (ir.CompilerIrValue.I64 s0)
                                          (ast.AstType.U64)))
                                      (ir.compiler-ir-instr-builder-push!
                                        (&mut out)
                                        (ir.CompilerIrInstr.Load
                                          (array-ref w0-var p)
                                          (ir.CompilerIrValue.Var ptr-v)
                                          (ast.AstType.U64)))))
                                  (when
                                    (and
                                      (>= s1 0)
                                      (= (array-ref place-w1 p) b)
                                      (>= (array-ref w1-var p) 0))
                                    (let
                                      [ptr-v : i64 next-var]
                                      (+= next-var 1)
                                      (ir.compiler-ir-instr-builder-push!
                                        (&mut out)
                                        (ir.CompilerIrInstr.Gep
                                          ptr-v
                                          (ir.CompilerIrValue.Var ctx-var)
                                          (ir.CompilerIrValue.I64 s1)
                                          (ast.AstType.U64)))
                                      (ir.compiler-ir-instr-builder-push!
                                        (&mut out)
                                        (ir.CompilerIrInstr.Load
                                          (array-ref w1-var p)
                                          (ir.CompilerIrValue.Var ptr-v)
                                          (ast.AstType.I64)))))]
                                [(= kind 2)
                                  (when
                                    (and
                                      (>= s0 0)
                                      (>= s1 0)
                                      (= (array-ref place-main p) b))
                                    (match (ir.compiler-ir-param-seq-borrow
                                      params
                                      p)
                                      [(Param _ pty old-pv)
                                        (let
                                          [pv : i64 (array-ref vmap old-pv)]
                                          [p0 : i64 next-var]
                                          [v0 : i64 (+ next-var 1)]
                                          [p1 : i64 (+ next-var 2)]
                                          [v1 : i64 (+ next-var 3)]
                                          (+= next-var 4)
                                          (ir.compiler-ir-instr-builder-push!
                                            (&mut out)
                                            (ir.CompilerIrInstr.Gep
                                              p0
                                              (ir.CompilerIrValue.Var ctx-var)
                                              (ir.CompilerIrValue.I64 s0)
                                              (ast.AstType.U64)))
                                          (ir.compiler-ir-instr-builder-push!
                                            (&mut out)
                                            (ir.CompilerIrInstr.Load
                                              v0
                                              (ir.CompilerIrValue.Var p0)
                                              (ast.AstType.U64)))
                                          (ir.compiler-ir-instr-builder-push!
                                            (&mut out)
                                            (ir.CompilerIrInstr.Gep
                                              p1
                                              (ir.CompilerIrValue.Var ctx-var)
                                              (ir.CompilerIrValue.I64 s1)
                                              (ast.AstType.U64)))
                                          (ir.compiler-ir-instr-builder-push!
                                            (&mut out)
                                            (ir.CompilerIrInstr.Load
                                              v1
                                              (ir.CompilerIrValue.Var p1)
                                              (ast.AstType.I64)))
                                          (ir.compiler-ir-instr-builder-push!
                                            (&mut out)
                                            (ir.CompilerIrInstr.Pack
                                              pv
                                              (ir.compiler-ir-value-seq2
                                                (ir.CompilerIrValue.Var v0)
                                                (ir.CompilerIrValue.Var v1))
                                              (ast.ty-node-persist pty))))]))]
                                [else unit]))))
                        ;; 3. Emit remaining instructions with direct var
                        ;;    substitution and on-demand local rematerialization.
                        (for [i (iterator.range insert-pos instrs.len)]
                          (let
                            [instr (ir.compiler-ir-instr-seq-borrow instrs i)]
                            [handled? : bool false]
                            (match instr
                              [(Word dst (Var src) lane wty)
                                (when
                                  (and (>= src 0) (< src vars))
                                  (let
                                    [p : i64 (array-ref var-to-p src)]
                                    (when
                                      (and
                                        (>= p 0)
                                        (ipa-plan-word-only? plan f p))
                                      (let
                                        [wv : i64
                                          (if (= lane 0)
                                            (array-ref w0-var p)
                                            (array-ref w1-var p))]
                                        (if (>= wv 0)
                                          (begin
                                            (when
                                              (or
                                                (< dst 0)
                                                (>= dst vars)
                                                (<
                                                  (array-ref global-subst dst)
                                                  0))
                                              (ir.compiler-ir-instr-builder-push!
                                                (&mut out)
                                                (ir.CompilerIrInstr.Mov
                                                  dst
                                                  (ir.CompilerIrValue.Var wv)
                                                  (ast.ty-node-persist wty))))
                                            (set! handled? true))
                                          (let
                                            [slot : i64
                                              (if (= lane 0)
                                                (ipa-plan-slot0 plan f p)
                                                (ipa-plan-slot1 plan f p))]
                                            (when
                                              (>= slot 0)
                                              (let
                                                [ptr-v : i64 next-var]
                                                (+= next-var 1)
                                                (ir.compiler-ir-instr-builder-push!
                                                  (&mut out)
                                                  (ir.CompilerIrInstr.Gep
                                                    ptr-v
                                                    (ir.CompilerIrValue.Var
                                                      ctx-var)
                                                    (ir.CompilerIrValue.I64
                                                      slot)
                                                    (ast.AstType.U64)))
                                                (ir.compiler-ir-instr-builder-push!
                                                  (&mut out)
                                                  (ir.CompilerIrInstr.Load
                                                    dst
                                                    (ir.CompilerIrValue.Var
                                                      ptr-v)
                                                    (ast.ty-node-persist wty)))
                                                (set! handled? true)))))))))]
                              [_ unit])
                            (unless
                              handled?
                              ;; Materialize any remat-main params used by instr.
                              (set! uses.len 0)
                              (ir.compiler-ir-instr-uses-into!
                                instr
                                (&mut uses))
                              (for [u (& uses)]
                                (when
                                  (and
                                    (= u.kind (ir.CompilerIrUseKind.VarUse))
                                    (>= u.id 0)
                                    (< u.id vars))
                                  (let
                                    [p : i64 (array-ref var-to-p u.id)]
                                    (when
                                      (and
                                        (>= p 0)
                                        (array-ref remat-main p)
                                        (< (array-ref blk-mat p) 0))
                                      (let
                                        [s0 : i64 (ipa-plan-slot0 plan f p)]
                                        [s1 : i64 (ipa-plan-slot1 plan f p)]
                                        (match (ir.compiler-ir-param-seq-borrow
                                          params
                                          p)
                                          [(Param _ pty _)
                                            (let
                                              [kind : i64
                                                (ipa-pack-param-kind
                                                  type-segment-bases
                                                  pty)]
                                              (cond
                                                [(and (= kind 1) (>= s0 0))
                                                  (let
                                                    [ptr-v : i64 next-var]
                                                    [lv : i64 (+ next-var 1)]
                                                    (+= next-var 2)
                                                    (ir.compiler-ir-instr-builder-push!
                                                      (&mut out)
                                                      (ir.CompilerIrInstr.Gep
                                                        ptr-v
                                                        (ir.CompilerIrValue.Var
                                                          ctx-var)
                                                        (ir.CompilerIrValue.I64
                                                          s0)
                                                        (ast.AstType.U64)))
                                                    (ir.compiler-ir-instr-builder-push!
                                                      (&mut out)
                                                      (ir.CompilerIrInstr.Load
                                                        lv
                                                        (ir.CompilerIrValue.Var
                                                          ptr-v)
                                                        (ast.ty-node-persist
                                                          pty)))
                                                    (set!
                                                      (array-ref blk-mat p)
                                                      lv))]
                                                [(and
                                                    (= kind 2)
                                                    (>= s0 0)
                                                    (>= s1 0))
                                                  (let
                                                    [p0 : i64 next-var]
                                                    [v0 : i64 (+ next-var 1)]
                                                    [p1 : i64 (+ next-var 2)]
                                                    [v1 : i64 (+ next-var 3)]
                                                    [lv : i64 (+ next-var 4)]
                                                    (+= next-var 5)
                                                    (ir.compiler-ir-instr-builder-push!
                                                      (&mut out)
                                                      (ir.CompilerIrInstr.Gep
                                                        p0
                                                        (ir.CompilerIrValue.Var
                                                          ctx-var)
                                                        (ir.CompilerIrValue.I64
                                                          s0)
                                                        (ast.AstType.U64)))
                                                    (ir.compiler-ir-instr-builder-push!
                                                      (&mut out)
                                                      (ir.CompilerIrInstr.Load
                                                        v0
                                                        (ir.CompilerIrValue.Var
                                                          p0)
                                                        (ast.AstType.U64)))
                                                    (ir.compiler-ir-instr-builder-push!
                                                      (&mut out)
                                                      (ir.CompilerIrInstr.Gep
                                                        p1
                                                        (ir.CompilerIrValue.Var
                                                          ctx-var)
                                                        (ir.CompilerIrValue.I64
                                                          s1)
                                                        (ast.AstType.U64)))
                                                    (ir.compiler-ir-instr-builder-push!
                                                      (&mut out)
                                                      (ir.CompilerIrInstr.Load
                                                        v1
                                                        (ir.CompilerIrValue.Var
                                                          p1)
                                                        (ast.AstType.I64)))
                                                    (ir.compiler-ir-instr-builder-push!
                                                      (&mut out)
                                                      (ir.CompilerIrInstr.Pack
                                                        lv
                                                        (ir.compiler-ir-value-seq2
                                                          (ir.CompilerIrValue.Var
                                                            v0)
                                                          (ir.CompilerIrValue.Var
                                                            v1))
                                                        (ast.ty-node-persist
                                                          pty)))
                                                    (set!
                                                      (array-ref blk-mat p)
                                                      lv))]
                                                [else unit]))]))))))
                              (ir.compiler-ir-instr-builder-push!
                                (&mut out)
                                (ipa-rewrite-instr-vars
                                  (&mut rw)
                                  (& global-subst)
                                  (& var-to-p)
                                  (& blk-mat)
                                  vars
                                  true
                                  (ir.compiler-ir-instr-seq-ref instrs i)))
                              ;; Reset block remat cache across calls so values
                              ;; never spill across a call boundary.
                              (when
                                (ipa-instr-is-call? instr)
                                (for [p (iterator.range 0 np)]
                                  (set! (array-ref blk-mat p) -1))))))
                        (ir.compiler-ir-block-builder-push!
                          (&mut out-blocks)
                          (ir.CompilerIrBlock.Block
                            lbl
                            (ir.compiler-ir-instr-builder-to-seq out)))))]))
              (ir.CompilerIrFunction.Function
                clone-sym
                new-params
                (ast.ty-node-persist ret)
                next-var
                (ir.compiler-ir-block-builder-to-list out-blocks)
                (ir.CompilerIrFunctionAbi.Ordinary)
                cold?))]))]))

;; Emit packing `StorePtr` instructions for one packed call site / wrapper.
;; Non-Var scalar constants are staged through a typed `Mov` so `StorePtr`
;; always stores a register-class `Var` on both Linux and Win64/PIC.
(define (ipa-emit-pack-stores!
  [type-segment-bases : i64]
  [out : (&mut ir.CompilerIrInstrBuilder)]
  [next-var : (&mut (__tl_dyn-array i64))]
  [ctx-addr-var : i64]
  [plan : (& IpaPackPlan)]
  [callee : i64]
  [callee-params : (& callee-params ir.CompilerIrParamSeq)]
  [args : (& args ir.CompilerIrCallArgs)]) : unit
  (let
    [mask : i64 (array-ref plan.fn-mask callee)]
    (for [p (iterator.range 0 callee-params.len)]
      (when
        (ipa-mask-has? mask p)
        (let
          [s0 : i64 (ipa-plan-slot0 plan callee p)]
          [s1 : i64 (ipa-plan-slot1 plan callee p)]
          [arg (ipa-pack-call-arg-borrow args p)]
          (match (ir.compiler-ir-param-seq-borrow callee-params p)
            [(Param _ pty _)
              (let
                [kind : i64 (ipa-pack-param-kind type-segment-bases pty)]
                (cond
                  [(and (= kind 1) (>= s0 0))
                    (let
                      [val-to-store : ir.CompilerIrValue
                        (match arg
                          [(Var v) (ir.CompilerIrValue.Var v)]
                          [_
                            (let
                              [tmp : i64 (array-ref next-var 0)]
                              (set! (array-ref next-var 0) (+ tmp 1))
                              (ir.compiler-ir-instr-builder-push!
                                out
                                (ir.CompilerIrInstr.Mov
                                  tmp
                                  (ir.compiler-ir-clone-value arg)
                                  (ast.ty-node-persist pty)))
                              (ir.CompilerIrValue.Var tmp))])]
                      [ptr-v : i64 (array-ref next-var 0)]
                      (set! (array-ref next-var 0) (+ ptr-v 1))
                      (ir.compiler-ir-instr-builder-push!
                        out
                        (ir.CompilerIrInstr.Gep
                          ptr-v
                          (ir.CompilerIrValue.Var ctx-addr-var)
                          (ir.CompilerIrValue.I64 s0)
                          (ast.AstType.U64)))
                      (ir.compiler-ir-instr-builder-push!
                        out
                        (ir.CompilerIrInstr.StorePtr
                          (ir.CompilerIrValue.Var ptr-v)
                          val-to-store
                          (ast.ty-node-persist pty))))]
                  [(= kind 2)
                    (when
                      (>= s0 0)
                      (let
                        [w0 : i64 (array-ref next-var 0)]
                        [p0 : i64 (+ w0 1)]
                        (set! (array-ref next-var 0) (+ w0 2))
                        (ir.compiler-ir-instr-builder-push!
                          out
                          (ir.CompilerIrInstr.Word
                            w0
                            (ir.compiler-ir-clone-value arg)
                            0
                            (ast.AstType.U64)))
                        (ir.compiler-ir-instr-builder-push!
                          out
                          (ir.CompilerIrInstr.Gep
                            p0
                            (ir.CompilerIrValue.Var ctx-addr-var)
                            (ir.CompilerIrValue.I64 s0)
                            (ast.AstType.U64)))
                        (ir.compiler-ir-instr-builder-push!
                          out
                          (ir.CompilerIrInstr.StorePtr
                            (ir.CompilerIrValue.Var p0)
                            (ir.CompilerIrValue.Var w0)
                            (ast.AstType.U64)))))
                    (when
                      (>= s1 0)
                      (let
                        [w1 : i64 (array-ref next-var 0)]
                        [p1 : i64 (+ w1 1)]
                        (set! (array-ref next-var 0) (+ w1 2))
                        (ir.compiler-ir-instr-builder-push!
                          out
                          (ir.CompilerIrInstr.Word
                            w1
                            (ir.compiler-ir-clone-value arg)
                            1
                            (ast.AstType.I64)))
                        (ir.compiler-ir-instr-builder-push!
                          out
                          (ir.CompilerIrInstr.Gep
                            p1
                            (ir.CompilerIrValue.Var ctx-addr-var)
                            (ir.CompilerIrValue.I64 s1)
                            (ast.AstType.U64)))
                        (ir.compiler-ir-instr-builder-push!
                          out
                          (ir.CompilerIrInstr.StorePtr
                            (ir.CompilerIrValue.Var p1)
                            (ir.CompilerIrValue.Var w1)
                            (ast.AstType.I64)))))]
                  [else unit]))]))))))

;; Build thin wrapper replacing an SCC original `F`:
;; entry: Alloc x N -> AddrOf ctx -> StorePtrs -> Call F__ipa_pack -> Return.
;; Never uses TailCall because `ctx` lives on the wrapper's stack frame.
(define (ipa-build-scc-wrapper
  [pools : ast.AstNodePoolContext]
  [type-segment-bases : i64]
  [functions : (& ir.CompilerIrFunctionSeq)]
  [plan : (& IpaPackPlan)]
  [f : i64]) : ir.CompilerIrFunction
  (match (ir.compiler-ir-function-seq-borrow functions f)
    [(Function fname params ret _ _ _ cold?)
      (let
        [mask : i64 (array-ref plan.fn-mask f)]
        [slot-count : i64 (array-ref plan.fn-slot-count f)]
        [clone-sym : i64 (array-ref plan.fn-clone-sym f)]
        [arr-ty : ast.AstType
          (ast.ast-ty-array-with-pools pools (& (ast.AstType.U64)) slot-count)]
        ;; Fresh var ids strictly above every parameter var id.
        [max-pv : i64 -1]
        (for [p (iterator.range 0 params.len)]
          (let
            [pv : i64 (ipa-pack-param-var params p)]
            (when (> pv max-pv) (set! max-pv pv))))
        (let
          [next-var : (__tl_dyn-array i64) (__tl_make-array i64 1)]
          [out : ir.CompilerIrInstrBuilder
            (ir.compiler-ir-instr-builder-with-capacity (+ (* slot-count 5) 8))]
          [param-vals : ir.CompilerIrValueBuilder
            (ir.compiler-ir-value-builder-with-capacity params.len)]
          [pb : ir.CompilerIrParamBuilder
            (ir.compiler-ir-param-builder-with-capacity params.len)]
          (set! (array-ref next-var 0) (+ max-pv 1))
          (for [p (iterator.range 0 params.len)]
            (match (ir.compiler-ir-param-seq-borrow params p)
              [(Param pname pty pvar)
                (ir.compiler-ir-param-builder-push!
                  (&mut pb)
                  (ir.CompilerIrParam.Param
                    (string.copy pname)
                    (ast.ty-node-persist pty)
                    pvar))
                (ir.compiler-ir-value-builder-push!
                  (&mut param-vals)
                  (ir.CompilerIrValue.Var pvar))]))
          ;; Emit N consecutive Alloc instructions + AddrOf of the last one.
          (let
            [v0 : i64 (array-ref next-var 0)]
            [vlast : i64 (+ v0 (- slot-count 1))]
            [ctx-addr : i64 (+ v0 slot-count)]
            (set! (array-ref next-var 0) (+ ctx-addr 1))
            (for [k (iterator.range 0 slot-count)]
              (ir.compiler-ir-instr-builder-push!
                (&mut out)
                (ir.CompilerIrInstr.Alloc
                  (+ v0 k)
                  (ast.ty-node-persist (& arr-ty)))))
            (ir.compiler-ir-instr-builder-push!
              (&mut out)
              (ir.CompilerIrInstr.AddrOf ctx-addr vlast slot-count))
            (let
              [pseq : ir.CompilerIrValueSeq
                (ir.compiler-ir-value-builder-to-seq param-vals)]
              [pargs : ir.CompilerIrCallArgs
                (ir.compiler-ir-call-args-from-seq (& pseq))]
              (ipa-emit-pack-stores!
                type-segment-bases
                (&mut out)
                (&mut next-var)
                ctx-addr
                plan
                f
                params
                (& pargs)))
            ;; Call F__ipa_pack(ctx_addr, varying...)
            (let
              [call-vb : ir.CompilerIrValueBuilder
                (ir.compiler-ir-value-builder-with-capacity (+ params.len 1))]
              [call-dst : i64 (array-ref next-var 0)]
              (set! (array-ref next-var 0) (+ call-dst 1))
              (ir.compiler-ir-value-builder-push!
                (&mut call-vb)
                (ir.CompilerIrValue.Var ctx-addr))
              (for [p (iterator.range 0 params.len)]
                (unless
                  (ipa-mask-has? mask p)
                  (ir.compiler-ir-value-builder-push!
                    (&mut call-vb)
                    (ir.CompilerIrValue.Var (ipa-pack-param-var params p)))))
              (let
                [call-vseq : ir.CompilerIrValueSeq
                  (ir.compiler-ir-value-builder-to-seq call-vb)]
                (ir.compiler-ir-instr-builder-push!
                  (&mut out)
                  (ir.CompilerIrInstr.Call
                    call-dst
                    clone-sym
                    (ir.compiler-ir-call-args-from-seq (& call-vseq))
                    (ast.ty-node-persist ret)))
                (ir.compiler-ir-instr-builder-push!
                  (&mut out)
                  (match ret
                    [(ast.AstType.Unit)
                      (ir.CompilerIrInstr.Return (ir.CompilerIrMaybeValue.No))]
                    [_
                      (ir.CompilerIrInstr.Return
                        (ir.CompilerIrMaybeValue.Some
                          (ir.CompilerIrValue.Var call-dst)))]))))
            (let
              [bb : ir.CompilerIrBlockBuilder
                (ir.compiler-ir-block-builder-with-capacity 1)]
              (ir.compiler-ir-block-builder-push!
                (&mut bb)
                (ir.CompilerIrBlock.Block
                  (ir.compiler-ir-label (& "entry"))
                  (ir.compiler-ir-instr-builder-to-seq out)))
              (ir.CompilerIrFunction.Function
                fname
                (ir.compiler-ir-param-builder-to-seq pb)
                (ast.ty-node-persist ret)
                (array-ref next-var 0)
                (ir.compiler-ir-block-builder-to-list bb)
                (ir.CompilerIrFunctionAbi.Ordinary)
                cold?)))))]))

;; ---------------------------------------------------------------------------
;; Phase 4: Rewrite external callers for matching in-loop call sites
;; ---------------------------------------------------------------------------
(defstruct IpaCallerPackGroup
  (callee i64)
  (store-blk i64)
  (ctx-addr-var i64)
  (v0-alloc-var i64)
  (slot-count i64)
  (rep-block i64)
  (rep-instr i64))

(defstruct IpaCallerRedirect
  (block i64)
  (instr i64)
  (callee i64)
  (group-idx i64))

(define (ipa-group-matches?
  [seq : (& seq ir.CompilerIrBlockSeq)]
  [group : (& IpaCallerPackGroup)]
  [callee : i64]
  [store-blk : i64]
  [mask : i64]
  [args : (& ir.CompilerIrCallArgs)]
  [nparams : i64]) : bool
  (when
    (or (!= group.callee callee) (!= group.store-blk store-blk))
    (return false))
  (match (ir.compiler-ir-block-seq-borrow seq group.rep-block)
    [(Block _ rep-instrs)
      (match (ir.compiler-ir-instr-seq-borrow rep-instrs group.rep-instr)
        [(Call _ _ rep-args _)
          (for [p (iterator.range 0 nparams)]
            (when
              (ipa-mask-has? mask p)
              (unless
                (ipa-pack-value-eq?
                  (ipa-pack-call-arg-borrow rep-args p)
                  (ipa-pack-call-arg-borrow args p))
                (return false))))
          true]
        [_ false])]))

(define (ipa-rewrite-caller-function
  [pools : ast.AstNodePoolContext]
  [type-segment-bases : i64]
  [functions : (& functions ir.CompilerIrFunctionSeq)]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [plan : (& IpaPackPlan)]
  [caller-fn : ir.CompilerIrFunction]
  [c : i64]
  [redirected-total : (&mut (__tl_dyn-array i64))]) : ir.CompilerIrFunction
  (match (& caller-fn)
    [(Function cname cparams cret cvars cblocks cabi ccold?)
      ;; Quick pre-scan: skip if caller has TailCall or no direct Call to any
      ;; planned callee.
      (let
        [has-target? : bool false]
        [has-tail? : bool false]
        (match cblocks
          [(Array seq)
            (for [b (iterator.range 0 seq.len)]
              (when has-tail? (break))
              (match (ir.compiler-ir-block-seq-borrow seq b)
                [(Block _ instrs)
                  (for [i (iterator.range 0 instrs.len)]
                    (match (ir.compiler-ir-instr-seq-borrow instrs i)
                      [(or (TailCall _ _ _) (TailCallIndirect _ _ _))
                        (set! has-tail? true)
                        (break)]
                      [(Call _ cal-sym args _)
                        (when
                          (ipa-pack-call-args-non-sret? args)
                          (let
                            [f : i64
                              (ipa_i64_map.get-value-or
                                fn-id-to-idx
                                (ir.compiler-ir-symbol-id cal-sym)
                                -1)]
                            (when
                              (and
                                (>= f 0)
                                (!= f c)
                                (!=
                                  (array-ref plan.fn-kind f)
                                  ipa-pack-kind-none))
                              (set! has-target? true))))]
                      [_ unit]))]))])
        (when (or has-tail? (not has-target?)) (return caller-fn)))
      (let
        [cfg : IpaCfg (ipa-cfg-build cblocks)]
        [loops : IpaLoops (ipa-loops-build (& cfg))]
        (when (= loops.loop-count 0) (return caller-fn))
        (let
          [has-child-loop : (__tl_dyn-array bool)
            (ipa-loops-build-has-child (& loops))]
          [def-blk : (__tl_dyn-array i64)
            (ipa-build-def-blocks cparams cvars cblocks)]
          [next-var : (__tl_dyn-array i64) (__tl_make-array i64 1)]
          [groups : (__tl_dyn-array IpaCallerPackGroup)
            (__tl_make-array IpaCallerPackGroup 8)]
          [group-count : i64 0]
          [redirs : (__tl_dyn-array IpaCallerRedirect)
            (__tl_make-array IpaCallerRedirect 8)]
          [redir-count : i64 0]
          (set! (array-ref next-var 0) cvars)
          (match cblocks
            [(Array seq)
              (for [b (iterator.range 0 seq.len)]
                (let
                  [lin : i64 (array-ref loops.innermost b)]
                  (when
                    (>= lin 0)
                    (match (ir.compiler-ir-block-seq-borrow seq b)
                      [(Block _ instrs)
                        (for [i (iterator.range 0 instrs.len)]
                          (match (ir.compiler-ir-instr-seq-borrow instrs i)
                            [(Call _ cal-sym args _)
                              (when
                                (ipa-pack-call-args-non-sret? args)
                                (let
                                  [f : i64
                                    (ipa_i64_map.get-value-or
                                      fn-id-to-idx
                                      (ir.compiler-ir-symbol-id cal-sym)
                                      -1)]
                                  (when
                                    (and
                                      (>= f 0)
                                      (!= f c)
                                      (!=
                                        (array-ref plan.fn-kind f)
                                        ipa-pack-kind-none)
                                      (or
                                        (!=
                                          (array-ref plan.fn-kind f)
                                          ipa-pack-kind-loop)
                                        (not (array-ref has-child-loop lin))
                                        (>=
                                          (array-ref plan.fn-slot-count f)
                                          ipa-pack-outer-loop-min-words)))
                                    (match (ir.compiler-ir-function-seq-borrow
                                      functions
                                      f)
                                      [(Function _ f-params _ _ _ _ _)
                                        (when
                                          (=
                                            (ir.compiler-ir-call-args-count
                                              args)
                                            f-params.len)
                                          (let
                                            [mask : i64
                                              (array-ref plan.fn-mask f)]
                                            [store-blk : i64
                                              (ipa-choose-caller-store-block
                                                type-segment-bases
                                                (& cfg)
                                                (& loops)
                                                (& def-blk)
                                                cvars
                                                b
                                                args
                                                f-params
                                                mask)]
                                            (when
                                              (>= store-blk 0)
                                              ;; Reuse an existing pack group if
                                              ;; (callee, store-blk, packed args)
                                              ;; are identical.
                                              (let
                                                [gidx : i64 -1]
                                                (for [g
                                                  (iterator.range 0 group-count)]
                                                  (when
                                                    (ipa-group-matches?
                                                      seq
                                                      (& (array-ref groups g))
                                                      f
                                                      store-blk
                                                      mask
                                                      args
                                                      f-params.len)
                                                    (set! gidx g)
                                                    (break)))
                                                (when
                                                  (< gidx 0)
                                                  (let
                                                    [sc : i64
                                                      (array-ref
                                                        plan.fn-slot-count
                                                        f)]
                                                    [v0 : i64
                                                      (array-ref next-var 0)]
                                                    [ctx-addr : i64 (+ v0 sc)]
                                                    (set!
                                                      (array-ref next-var 0)
                                                      (+ ctx-addr 1))
                                                    (when
                                                      (>=
                                                        group-count
                                                        (array-length groups))
                                                      (let
                                                        [grown : (__tl_dyn-array
                                                          IpaCallerPackGroup)
                                                          (__tl_make-array
                                                            IpaCallerPackGroup
                                                            (*
                                                              (array-length
                                                                groups)
                                                              2))]
                                                        (for [k
                                                          (iterator.range
                                                            0
                                                            group-count)]
                                                          (set!
                                                            (array-ref grown k)
                                                            (array-ref groups k)))
                                                        (set! groups grown)))
                                                    (set!
                                                      (array-ref
                                                        groups
                                                        group-count)
                                                      (IpaCallerPackGroup
                                                        f
                                                        store-blk
                                                        ctx-addr
                                                        v0
                                                        sc
                                                        b
                                                        i))
                                                    (set! gidx group-count)
                                                    (+= group-count 1)))
                                                (when
                                                  (>=
                                                    redir-count
                                                    (array-length redirs))
                                                  (let
                                                    [grown : (__tl_dyn-array
                                                      IpaCallerRedirect)
                                                      (__tl_make-array
                                                        IpaCallerRedirect
                                                        (*
                                                          (array-length redirs)
                                                          2))]
                                                    (for [k
                                                      (iterator.range
                                                        0
                                                        redir-count)]
                                                      (set!
                                                        (array-ref grown k)
                                                        (array-ref redirs k)))
                                                    (set! redirs grown)))
                                                (set!
                                                  (array-ref redirs redir-count)
                                                  (IpaCallerRedirect b i f gidx))
                                                (+= redir-count 1)))))]))))]
                            [_ unit]))]))))])
          (when (= redir-count 0) (return caller-fn))
          (set!
            (array-ref redirected-total 0)
            (+ (array-ref redirected-total 0) redir-count))
          ;; Rebuild caller blocks:
          ;;   - Entry block 0 prepends all `Alloc`xN + `AddrOf` for all groups.
          ;;   - Each group's `store-blk` appends `StorePtr`s right before its
          ;;     terminator.
          ;;   - Each redirected `Call` calls `F__ipa_pack(ctx, varying...)`.
          (match cblocks
            [(Array seq)
              (let
                [out-blocks : ir.CompilerIrBlockBuilder
                  (ir.compiler-ir-block-builder-with-capacity seq.len)]
                (for [b (iterator.range 0 seq.len)]
                  (match (ir.compiler-ir-block-seq-borrow seq b)
                    [(Block lbl instrs)
                      (let
                        [out : ir.CompilerIrInstrBuilder
                          (ir.compiler-ir-instr-builder-with-capacity
                            (+ instrs.len 8))]
                        ;; Prepend entry-block Alloc+AddrOf strictly in block 0.
                        (when
                          (= b 0)
                          (for [g (iterator.range 0 group-count)]
                            (let
                              [grp (& (array-ref groups g))]
                              [arr-ty : ast.AstType
                                (ast.ast-ty-array-with-pools
                                  pools
                                  (& (ast.AstType.U64))
                                  grp.slot-count)]
                              (for [k (iterator.range 0 grp.slot-count)]
                                (ir.compiler-ir-instr-builder-push!
                                  (&mut out)
                                  (ir.CompilerIrInstr.Alloc
                                    (+ grp.v0-alloc-var k)
                                    (ast.ty-node-persist (& arr-ty)))))
                              (ir.compiler-ir-instr-builder-push!
                                (&mut out)
                                (ir.CompilerIrInstr.AddrOf
                                  grp.ctx-addr-var
                                  (+ grp.v0-alloc-var (- grp.slot-count 1))
                                  grp.slot-count)))))
                        ;; Copy instructions [0 .. len-2], redirecting calls.
                        (let
                          [body-end : i64
                            (if (> instrs.len 0)
                              (- instrs.len 1)
                              0)]
                          (for [i (iterator.range 0 body-end)]
                            (let
                              [ridx : i64 -1]
                              (for [r (iterator.range 0 redir-count)]
                                (let
                                  [rd (& (array-ref redirs r))]
                                  (when
                                    (and (= rd.block b) (= rd.instr i))
                                    (set! ridx r)
                                    (break))))
                              (if (>= ridx 0)
                                (let
                                  [rd (& (array-ref redirs ridx))]
                                  [grp (& (array-ref groups rd.group-idx))]
                                  [f : i64 rd.callee]
                                  [mask : i64 (array-ref plan.fn-mask f)]
                                  (match (ir.compiler-ir-instr-seq-borrow
                                    instrs
                                    i)
                                    [(Call dst _ args call-ty)
                                      (let
                                        [nargs : i64
                                          (ir.compiler-ir-call-args-count args)]
                                        [vb : ir.CompilerIrValueBuilder
                                          (ir.compiler-ir-value-builder-with-capacity
                                            (+ nargs 1))]
                                        (ir.compiler-ir-value-builder-push!
                                          (&mut vb)
                                          (ir.CompilerIrValue.Var
                                            grp.ctx-addr-var))
                                        (for [p (iterator.range 0 nargs)]
                                          (unless
                                            (ipa-mask-has? mask p)
                                            (ir.compiler-ir-value-builder-push!
                                              (&mut vb)
                                              (ir.compiler-ir-clone-value
                                                (ipa-pack-call-arg-borrow
                                                  args
                                                  p)))))
                                        (let
                                          [vseq : ir.CompilerIrValueSeq
                                            (ir.compiler-ir-value-builder-to-seq
                                              vb)]
                                          (ir.compiler-ir-instr-builder-push!
                                            (&mut out)
                                            (ir.CompilerIrInstr.Call
                                              dst
                                              (array-ref plan.fn-clone-sym f)
                                              (ir.compiler-ir-call-args-from-seq
                                                (& vseq))
                                              (ast.ty-node-persist call-ty)))))]
                                    [_
                                      (ir.compiler-ir-instr-builder-push!
                                        (&mut out)
                                        (ir.compiler-ir-instr-seq-ref instrs i))]))
                                (ir.compiler-ir-instr-builder-push!
                                  (&mut out)
                                  (ir.compiler-ir-instr-seq-ref instrs i)))))
                          ;; Emit pack stores for groups assigned to `b` right
                          ;; before the terminator.
                          (for [g (iterator.range 0 group-count)]
                            (let
                              [grp (& (array-ref groups g))]
                              (when
                                (= grp.store-blk b)
                                (match (ir.compiler-ir-function-seq-borrow
                                  functions
                                  grp.callee)
                                  [(Function _ f-params _ _ _ _ _)
                                    (match (ir.compiler-ir-block-seq-borrow
                                      seq
                                      grp.rep-block)
                                      [(Block _ rep-instrs)
                                        (match (ir.compiler-ir-instr-seq-borrow
                                          rep-instrs
                                          grp.rep-instr)
                                          [(Call _ _ rep-args _)
                                            (ipa-emit-pack-stores!
                                              type-segment-bases
                                              (&mut out)
                                              (&mut next-var)
                                              grp.ctx-addr-var
                                              plan
                                              grp.callee
                                              f-params
                                              rep-args)]
                                          [_ unit])])]))))
                          ;; Append original terminator.
                          (when
                            (> instrs.len 0)
                            (ir.compiler-ir-instr-builder-push!
                              (&mut out)
                              (ir.compiler-ir-instr-seq-ref
                                instrs
                                (- instrs.len 1)))))
                        (ir.compiler-ir-block-builder-push!
                          (&mut out-blocks)
                          (ir.CompilerIrBlock.Block
                            lbl
                            (ir.compiler-ir-instr-builder-to-seq out))))]))
                (let
                  [pb : ir.CompilerIrParamBuilder
                    (ir.compiler-ir-param-builder-with-capacity cparams.len)]
                  (for [p (iterator.range 0 cparams.len)]
                    (match (ir.compiler-ir-param-seq-borrow cparams p)
                      [(Param pname pty pvar)
                        (ir.compiler-ir-param-builder-push!
                          (&mut pb)
                          (ir.CompilerIrParam.Param
                            (string.copy pname)
                            (ast.ty-node-persist pty)
                            pvar))]))
                  (ir.CompilerIrFunction.Function
                    cname
                    (ir.compiler-ir-param-builder-to-seq pb)
                    (ast.ty-node-persist cret)
                    (array-ref next-var 0)
                    (ir.compiler-ir-block-builder-to-list out-blocks)
                    (ir.compiler-ir-clone-function-abi pools cabi)
                    ccold?)))])))]))

;; ---------------------------------------------------------------------------
;; Top-level entry point
;; ---------------------------------------------------------------------------
(define (opt-ipa-arg-pack-program
  [pools : ast.AstNodePoolContext]
  [type-segment-bases : i64]
  [globals : (& ir.CompilerIrGlobalSeq)]
  [externs : (& ir.CompilerIrExternSeq)]
  [functions : ir.CompilerIrFunctionSeq]
  [library-mode? : bool]
  [trace? : bool]) : ir.CompilerIrFunctionSeq
  (when (or library-mode? (<= functions.len 0)) (return functions))
  ;; 1. Collect exported / non-packable symbols (provided externs, global inits,
  ;;    main).
  (let
    [n : i64 functions.len]
    [exported : ipa_i64_map.Map (ipa_i64_map.with-capacity 16)]
    [fn-id-to-idx : ipa_i64_map.Map (ipa_i64_map.with-capacity (+ (* n 2) 1))]
    [eligible : (__tl_dyn-array bool) (__tl_make-array bool n)]
    [packable-mask : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    [eligible-count : i64 0]
    (for [i (iterator.range 0 externs.len)]
      (match (ir.compiler-ir-extern-seq-borrow externs i)
        [(Extern name-id _ _ _ _ _ _ provided _ _ _ _)
          (when
            provided
            (ipa_i64_map.insert-ref!
              (&mut exported)
              (ir.compiler-ir-symbol-id name-id)
              1))]))
    (for [i (iterator.range 0 globals.len)]
      (match (ir.compiler-ir-global-seq-borrow globals i)
        [(Global _ _ (RuntimeGlobal init-sym) _)
          (ipa_i64_map.insert-ref!
            (&mut exported)
            (ir.compiler-ir-symbol-id init-sym)
            1)]
        [_ unit]))
    (for [i (iterator.range 0 n)]
      (match (ir.compiler-ir-function-seq-borrow (& functions) i)
        [(Function fname params _ vars blocks abi cold?)
          (let
            [sid : i64 (ir.compiler-ir-symbol-id fname)]
            (ipa_i64_map.insert-ref! (&mut fn-id-to-idx) sid i)
            (when
              (and
                (not cold?)
                (match abi
                  [(ir.CompilerIrFunctionAbi.Ordinary) true]
                  [_ false])
                (not (string.eq (ir.compiler-ir-symbol-text fname) "main"))
                (not (ipa_i64_map.contains? (& exported) sid))
                (> params.len 0)
                (<= params.len ipa-pack-max-params)
                (>=
                  (ipa-pack-function-gp-words type-segment-bases params)
                  ipa-pack-min-gp-words))
              (let
                [pmask : i64
                  (ipa-pack-compute-packable-mask
                    type-segment-bases
                    params
                    vars
                    blocks)]
                (when
                  (and
                    (>=
                      (ipa-pack-mask-words type-segment-bases params pmask)
                      ipa-pack-min-packed-words)
                    (>=
                      (ipa-pack-mask-gp-words type-segment-bases params pmask)
                      2))
                  (set! (array-ref eligible i) true)
                  (set! (array-ref packable-mask i) pmask)
                  (+= eligible-count 1)))))]))
    ;; Zero-overhead fast path when no callee has >6 GP arg words.
    (when (= eligible-count 0) (return functions))
    ;; 2. Initialize plan table.
    (let
      [plan : IpaPackPlan
        (IpaPackPlan
          (__tl_make-array i64 n)
          (__tl_make-array i64 n)
          (__tl_make-array i64 n)
          (__tl_make-array i64 n)
          (__tl_make-array i64 n)
          (__tl_make-array i64 (* n ipa-pack-max-params))
          (__tl_make-array i64 (* n ipa-pack-max-params))
          (__tl_make-array bool (* n ipa-pack-max-params))
          0)]
      (for [i (iterator.range 0 n)]
        (set! (array-ref plan.fn-scc i) -1)
        (set! (array-ref plan.fn-clone-sym i) -1))
      (for [i (iterator.range 0 (* n ipa-pack-max-params))]
        (set! (array-ref plan.param-slot0 i) -1)
        (set! (array-ref plan.param-slot1 i) -1))
      ;; 3. Phase 1: Recursive SCC analysis.
      (let
        [scc : IpaSccGraph
          (ipa-scc-build (& functions) (& fn-id-to-idx) (& eligible))]
        [members : (__tl_dyn-array i64) (__tl_make-array i64 n)]
        (for [sid (iterator.range 0 scc.scc-count)]
          (let
            [sz : i64 (array-ref scc.scc-size sid)]
            (cond
              [(= sz 1)
                (for [f (iterator.range 0 n)]
                  (when
                    (and
                      (= (array-ref scc.scc-of f) sid)
                      (array-ref scc.has-self-edge f))
                    (ipa-analyze-self-scc!
                      type-segment-bases
                      (& functions)
                      (& packable-mask)
                      f
                      sid
                      (& fn-id-to-idx)
                      (& scc.scc-of)
                      (&mut plan))
                    (break)))]
              [(>= sz 2)
                (let
                  [mcount : i64 0]
                  (for [f (iterator.range 0 n)]
                    (when
                      (= (array-ref scc.scc-of f) sid)
                      (set! (array-ref members mcount) f)
                      (+= mcount 1)))
                  (ipa-analyze-mutual-scc!
                    type-segment-bases
                    (& functions)
                    (& packable-mask)
                    sid
                    (& members)
                    mcount
                    (& fn-id-to-idx)
                    (& scc.scc-of)
                    (&mut plan)))]
              [else unit]))))
      ;; 4. Phase 2: Loop-invariant call-site analysis.
      (ipa-analyze-loop-sites!
        type-segment-bases
        (& functions)
        (& fn-id-to-idx)
        (& eligible)
        (& packable-mask)
        (&mut plan))
      (when (= plan.packed-count 0) (return functions))
      ;; 5. Mint clone symbols deterministically in function index order.
      (for [f (iterator.range 0 n)]
        (when
          (!= (array-ref plan.fn-kind f) ipa-pack-kind-none)
          (match (ir.compiler-ir-function-seq-borrow (& functions) f)
            [(Function fname _ _ _ _ _ _)
              (let
                [csym : i64 (ipa-mint-clone-symbol (& fn-id-to-idx) fname)]
                (set! (array-ref plan.fn-clone-sym f) csym))])))
      ;; 6. Rewrite non-SCC callers first so nested packed callees (e.g.,
      ;;    A__ipa_pack calling B__ipa_pack inside A's loop) inherit the
      ;;    already-redirected calls and entry/preheader stores when cloned.
      (let
        [step1-builder : ir.CompilerIrFunctionBuilder
          (ir.compiler-ir-function-builder-with-capacity n)]
        [redirected-total : (__tl_dyn-array i64) (__tl_make-array i64 1)]
        (for [i (iterator.range 0 n)]
          (if (= (array-ref plan.fn-kind i) ipa-pack-kind-scc)
            (ir.compiler-ir-function-builder-push!
              (&mut step1-builder)
              (ir.compiler-ir-function-seq-ref (& functions) i))
            (ir.compiler-ir-function-builder-push!
              (&mut step1-builder)
              (ipa-rewrite-caller-function
                pools
                type-segment-bases
                (& functions)
                (& fn-id-to-idx)
                (& plan)
                (ir.compiler-ir-function-seq-ref (& functions) i)
                i
                (&mut redirected-total)))))
        (let
          [step1-fns : ir.CompilerIrFunctionSeq
            (ir.compiler-ir-function-builder-to-seq step1-builder)]
          [out : ir.CompilerIrFunctionBuilder
            (ir.compiler-ir-function-builder-with-capacity
              (+ n plan.packed-count))]
          (for [i (iterator.range 0 n)]
            (if (= (array-ref plan.fn-kind i) ipa-pack-kind-scc)
              (ir.compiler-ir-function-builder-push!
                (&mut out)
                (ipa-build-scc-wrapper
                  pools
                  type-segment-bases
                  (& functions)
                  (& plan)
                  i))
              (ir.compiler-ir-function-builder-push!
                (&mut out)
                (ir.compiler-ir-function-seq-ref (& step1-fns) i))))
          (for [f (iterator.range 0 n)]
            (when
              (!= (array-ref plan.fn-kind f) ipa-pack-kind-none)
              (when
                trace?
                (match (ir.compiler-ir-function-seq-borrow (& functions) f)
                  [(Function fname _ _ _ _ _ _)
                    (io.print-error
                      (str_cat.str-cat
                        "ipa-arg-pack|fn="
                        (ir.compiler-ir-symbol-text fname)
                        "|kind="
                        (if (= (array-ref plan.fn-kind f) ipa-pack-kind-scc)
                          "scc"
                          "loop")
                        "|slots="
                        (string.int->string (array-ref plan.fn-slot-count f))
                        "\n"))]))
              (if (= (array-ref plan.fn-kind f) ipa-pack-kind-scc)
                (let
                  [clone-fn : ir.CompilerIrFunction
                    (ipa-build-packed-clone
                      pools
                      type-segment-bases
                      (& functions)
                      (& fn-id-to-idx)
                      (& plan)
                      f)]
                  (ir.compiler-ir-function-builder-push!
                    (&mut out)
                    (ipa-rewrite-caller-function
                      pools
                      type-segment-bases
                      (& functions)
                      (& fn-id-to-idx)
                      (& plan)
                      clone-fn
                      f
                      (&mut redirected-total))))
                (ir.compiler-ir-function-builder-push!
                  (&mut out)
                  (ipa-build-packed-clone
                    pools
                    type-segment-bases
                    (& step1-fns)
                    (& fn-id-to-idx)
                    (& plan)
                    f)))))
          (ir.compiler-ir-function-builder-to-seq out))))))