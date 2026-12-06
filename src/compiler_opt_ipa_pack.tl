;; compiler_opt_ipa_pack.tl - IPA Invariant-Arg Context Packing pass.
;;
;; Eliminates repeated >6-arg stack-argument re-staging on non-exported,
;; Ordinary-ABI callees across:
;;   (a) Loop-invariant direct call sites: pack >=3 invariant scalar/fat-ref
;;       arg words into a caller 0-pred entry stack buffer `ctx`, store once in
;;       the outermost admitting preheader (or entry), redirect in-loop calls.
;;   (b) Self- and mutually-recursive SCCs: align >=3 invariant words across
;;       every intra-SCC Call/TailCall, clone into `F__ipa_pack(ctx, varying...)`
;;       forwarding `ctx` unchanged, and replace original `F` with a thin wrapper.
;;
;; Unpacks inside `F__ipa_pack` are placed at NCD-outside-loops (or locally
;; rematerialized when live across calls), projecting word-only fat-ref params
;; directly to their live scalar words.
(import compiler_ast_types as ast)
(import compiler_ir_types as ir)
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as ipa_i64_map)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.str_cat)
(import stdlib.string)

;; ---------------------------------------------------------------------------
;; Constants, shared macros, and small helpers
;; ---------------------------------------------------------------------------
(define ipa-pack-min-gp-words : i64
  7)
(define ipa-pack-min-packed-words : i64
  3)

;; Avoid stealing a callee-saved reg across an outer loop with a nested loop
;; unless packed-word savings are large.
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

(defmacro (ipa-arr-push!
  [elem-ty : Expr]
  [arr : Expr]
  [len : Expr]
  [val : Expr]) : Expr
  `(begin
    (when
      (>= ,len (array-length ,arr))
      (let
        [cap : i64
          (if (= (array-length ,arr) 0)
            8
            (* (array-length ,arr) 2))]
        [grown : (__tl_dyn-array ,elem-ty) (__tl_make-array ,elem-ty cap)]
        (for [k (iterator.range 0 ,len)]
          (set! (array-ref grown k) (array-ref ,arr k)))
        (set! ,arr grown)))
    (set! (array-ref ,arr ,len) ,val)
    (+= ,len 1)))

(define (ipa-mask-bit [p : i64]) : i64
  (shl 1 p))

(define (ipa-mask-has? [mask : i64] [p : i64]) : bool
  (!= (bit-and mask (shl 1 p)) 0))

(define (ipa-never-type? [ty : (& ast.AstType)]) : bool
  (match ty
    [(ast.AstType.Never) true]
    [_ false]))

(define (ipa-next-var! [nv : (&mut (__tl_dyn-array i64))]) : i64
  (let
    [v : i64 (array-ref nv 0)]
    (set! (array-ref nv 0) (+ v 1))
    v))

;; 0 = not packable, 1 = 1-word scalar/ptr/float/thin-ref, 2 = 2-word fat ref.
(define (ipa-pack-param-kind [bases : i64] [ty : (& ast.AstType)]) : i64
  (match ty
    [(or (I64) (U64) (I32) (U32) (I16) (U16) (I8) (U8) (Bool) (Char) (F64) (F32)
         (Ptr _) (MutPtr _) (Func _ _) (CFunc _ _))
      1]
    [(or (Ref _ inner) (MutRef _ inner))
      (if (ast.ast-type-segment-bases-fat-referent? bases inner)
        2
        1)]
    [(Region _ inner)
      (ipa-pack-param-kind
        bases
        (& (ast.ast-type-segment-bases-get bases inner)))]
    [_ 0]))

(define (ipa-pack-param-gp-words [bases : i64] [ty : (& ast.AstType)]) : i64
  (match ty
    [(or (I64) (U64) (I32) (U32) (I16) (U16) (I8) (U8) (Bool) (Char) (Ptr _)
         (MutPtr _) (Func _ _) (CFunc _ _) (Box _) (DynArray _) (Str) (Bytes))
      1]
    [(String) 2]
    [(or (Ref _ inner) (MutRef _ inner))
      (if (ast.ast-type-segment-bases-fat-referent? bases inner)
        2
        1)]
    [(Region _ inner)
      (ipa-pack-param-gp-words
        bases
        (& (ast.ast-type-segment-bases-get bases inner)))]
    [_ 0]))

(define (ipa-param-kind-at
  [bases : i64]
  [params : (& ir.CompilerIrParamSeq)]
  [p : i64]) : i64
  (match (ir.compiler-ir-param-seq-borrow params p)
    [(Param _ ty _) (ipa-pack-param-kind bases ty)]))

(define (ipa-pack-function-gp-words
  [bases : i64]
  [params : (& ir.CompilerIrParamSeq)]) : i64
  (let
    [total : i64 0]
    (for [p (iterator.range 0 params.len)]
      (match (ir.compiler-ir-param-seq-borrow params p)
        [(Param _ ty _) (+= total (ipa-pack-param-gp-words bases ty))]))
    total))

(define (ipa-pack-mask-words
  [bases : i64]
  [params : (& ir.CompilerIrParamSeq)]
  [mask : i64]) : i64
  (let
    [total : i64 0]
    (for [p (iterator.range 0 params.len)]
      (when
        (ipa-mask-has? mask p)
        (+= total (ipa-param-kind-at bases params p))))
    total))

(define (ipa-pack-mask-gp-words
  [bases : i64]
  [params : (& ir.CompilerIrParamSeq)]
  [mask : i64]) : i64
  (let
    [total : i64 0]
    (for [p (iterator.range 0 params.len)]
      (when
        (ipa-mask-has? mask p)
        (match (ir.compiler-ir-param-seq-borrow params p)
          [(Param _ ty _) (+= total (ipa-pack-param-gp-words bases ty))])))
    total))

(define (ipa-pack-mask-ok?
  [bases : i64]
  [params : (& ir.CompilerIrParamSeq)]
  [mask : i64]) : bool
  (and
    (>= (ipa-pack-mask-words bases params mask) ipa-pack-min-packed-words)
    (>= (ipa-pack-mask-gp-words bases params mask) 2)))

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

;; Bitmask of packable params: kind in {1, 2}, distinct var IDs, never redefined
;; or addr-taken in `blocks`.
(define (ipa-pack-compute-packable-mask
  [bases : i64]
  [params : (& params ir.CompilerIrParamSeq)]
  [vars : i64]
  [blocks : (& blocks ir.CompilerIrBlockList)]) : i64
  (when (or (<= params.len 0) (> params.len ipa-pack-max-params)) (return 0))
  (let
    [mask : i64 0]
    [var-to-p : (__tl_dyn-array i64) (__tl_make-array i64 (+ vars 1))]
    (for [i (iterator.range 0 (+ vars 1))]
      (set! (array-ref var-to-p i) -1))
    (for [p (iterator.range 0 params.len)]
      (match (ir.compiler-ir-param-seq-borrow params p)
        [(Param _ ty v)
          (when
            (and (>= v 0) (< v vars) (> (ipa-pack-param-kind bases ty) 0))
            (if (>= (array-ref var-to-p v) 0)
              (set!
                mask
                (bit-and mask (bit-not (ipa-mask-bit (array-ref var-to-p v)))))
              (begin
                (set! (array-ref var-to-p v) p)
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
                    (and
                      (>= dst 0)
                      (< dst vars)
                      (>= (array-ref var-to-p dst) 0))
                    (set!
                      mask
                      (bit-and
                        mask
                        (bit-not (ipa-mask-bit (array-ref var-to-p dst))))))
                  (match instr
                    [(AddrOf _ src _)
                      (when
                        (and
                          (>= src 0)
                          (< src vars)
                          (>= (array-ref var-to-p src) 0))
                        (set!
                          mask
                          (bit-and
                            mask
                            (bit-not (ipa-mask-bit (array-ref var-to-p src))))))]
                    [_ unit])))]))])
    mask))

;; ---------------------------------------------------------------------------
;; CFG, Dominators, and Natural Loops (supplied by compiler_optimize.tl)
;; ---------------------------------------------------------------------------
(defstruct IpaCfgLoops
  (bcount i64)
  (labels (__tl_dyn-array i64))
  (id-map (__tl_dyn-array i64))
  (pred-off (__tl_dyn-array i64))
  (pred-edges (__tl_dyn-array i64))
  (rpo-num (__tl_dyn-array i64))
  (idom (__tl_dyn-array i64))
  (tin (__tl_dyn-array i64))
  (tout (__tl_dyn-array i64))
  (loop-count i64)
  (loop-header (__tl_dyn-array i64))
  (loop-preheader (__tl_dyn-array i64))
  (loop-parent (__tl_dyn-array i64))
  (loop-members (__tl_dyn-array bool))
  (innermost (__tl_dyn-array i64))
  (has-child (__tl_dyn-array bool)))

(define (ipa-cfg-label-id [cfg : (& IpaCfgLoops)] [label : i64]) : i64
  (ir.compiler-ir-label-id-find (& cfg.id-map) (& cfg.labels) label))

(define (ipa-cfg-entry-has-preds? [cfg : (& IpaCfgLoops)]) : bool
  (and
    (> cfg.bcount 0)
    (> (- (array-ref cfg.pred-off 1) (array-ref cfg.pred-off 0)) 0)))

(define (ipa-cfg-dominates? [cfg : (& IpaCfgLoops)] [a : i64] [b : i64]) : bool
  (if (or (< a 0) (>= a cfg.bcount) (< b 0) (>= b cfg.bcount))
    false
    (let
      [tin-a : i64 (array-ref cfg.tin a)]
      (and
        (>= tin-a 0)
        (<= tin-a (array-ref cfg.tin b))
        (<= (array-ref cfg.tout b) (array-ref cfg.tout a))))))

(define (ipa-cfg-intersect [cfg : (& IpaCfgLoops)] [b1 : i64] [b2 : i64]) : i64
  (let
    [f1 : i64 b1]
    [f2 : i64 b2]
    (while (!= f1 f2)
      (while (> (array-ref cfg.rpo-num f1) (array-ref cfg.rpo-num f2))
        (set! f1 (array-ref cfg.idom f1)))
      (while (> (array-ref cfg.rpo-num f2) (array-ref cfg.rpo-num f1))
        (set! f2 (array-ref cfg.idom f2))))
    f1))

(define (ipa-loops-contains? [cfg : (& IpaCfgLoops)] [loop-id : i64] [b : i64]) : bool
  (array-ref cfg.loop-members (+ (* loop-id cfg.bcount) b)))

(define (ipa-entry-starts-with-phi? [blocks : (& ir.CompilerIrBlockList)]) : bool
  (match blocks
    [(Array seq)
      (if (<= seq.len 0)
        false
        (match (ir.compiler-ir-block-seq-borrow seq 0)
          [(Block _ instrs)
            (and
              (> instrs.len 0)
              (match (ir.compiler-ir-instr-seq-borrow instrs 0)
                [(Phi _ _ _) true]
                [_ false]))]))]))

;; ---------------------------------------------------------------------------
;; Shared IR emission helpers (unpack, store, call-arg packing, ctx Alloc)
;; ---------------------------------------------------------------------------
(define (ipa-pack-call-args
  [ctx-var : i64]
  [mask : i64]
  [args : (& ir.CompilerIrCallArgs)]) : ir.CompilerIrCallArgs
  (let
    [nargs : i64 (ir.compiler-ir-call-args-count args)]
    [vb : ir.CompilerIrValueBuilder
      (ir.compiler-ir-value-builder-with-capacity (+ nargs 1))]
    (ir.compiler-ir-value-builder-push!
      (&mut vb)
      (ir.CompilerIrValue.Var ctx-var))
    (for [p (iterator.range 0 nargs)]
      (unless
        (ipa-mask-has? mask p)
        (ir.compiler-ir-value-builder-push!
          (&mut vb)
          (ir.compiler-ir-clone-value (ipa-pack-call-arg-borrow args p)))))
    (let
      [vseq : ir.CompilerIrValueSeq (ir.compiler-ir-value-builder-to-seq vb)]
      (ir.compiler-ir-call-args-from-seq (& vseq)))))

(define (ipa-emit-ctx-alloc!
  [pools : ast.AstNodePoolContext]
  [out : (&mut ir.CompilerIrInstrBuilder)]
  [v0 : i64]
  [ctx-addr : i64]
  [slot-count : i64]) : unit
  (let
    [arr-ty : ast.AstType
      (ast.ast-ty-array-with-pools pools (& (ast.AstType.U64)) slot-count)]
    (for [k (iterator.range 0 slot-count)]
      (ir.compiler-ir-instr-builder-push!
        out
        (ir.CompilerIrInstr.Alloc (+ v0 k) (ast.ty-node-persist (& arr-ty)))))
    (ir.compiler-ir-instr-builder-push!
      out
      (ir.CompilerIrInstr.AddrOf ctx-addr (+ v0 (- slot-count 1)) slot-count))))

(define (ipa-emit-load-slot!
  [out : (&mut ir.CompilerIrInstrBuilder)]
  [nv : (&mut (__tl_dyn-array i64))]
  [ctx-var : i64]
  [slot : i64]
  [ty : ast.AstType]
  [dst : i64]) : unit
  (let
    [ptr-v : i64 (ipa-next-var! nv)]
    (ir.compiler-ir-instr-builder-push!
      out
      (ir.CompilerIrInstr.Gep
        ptr-v
        (ir.CompilerIrValue.Var ctx-var)
        (ir.CompilerIrValue.I64 slot)
        (ast.AstType.U64)))
    (ir.compiler-ir-instr-builder-push!
      out
      (ir.CompilerIrInstr.Load dst (ir.CompilerIrValue.Var ptr-v) ty))))

(define (ipa-emit-unpack-param!
  [bases : i64]
  [out : (&mut ir.CompilerIrInstrBuilder)]
  [nv : (&mut (__tl_dyn-array i64))]
  [ctx-var : i64]
  [s0 : i64]
  [s1 : i64]
  [pty : (& ast.AstType)]
  [dst : i64]) : unit
  (let
    [kind : i64 (ipa-pack-param-kind bases pty)]
    (cond
      [(and (= kind 1) (>= s0 0))
        (ipa-emit-load-slot! out nv ctx-var s0 (ast.ty-node-persist pty) dst)]
      [(and (= kind 2) (>= s0 0) (>= s1 0))
        (let
          [v0 : i64 (ipa-next-var! nv)]
          [v1 : i64 (ipa-next-var! nv)]
          (ipa-emit-load-slot! out nv ctx-var s0 (ast.AstType.U64) v0)
          (ipa-emit-load-slot! out nv ctx-var s1 (ast.AstType.I64) v1)
          (ir.compiler-ir-instr-builder-push!
            out
            (ir.CompilerIrInstr.Pack
              dst
              (ir.compiler-ir-value-seq2
                (ir.CompilerIrValue.Var v0)
                (ir.CompilerIrValue.Var v1))
              (ast.ty-node-persist pty))))]
      [else unit])))

(define (ipa-emit-store-slot!
  [out : (&mut ir.CompilerIrInstrBuilder)]
  [nv : (&mut (__tl_dyn-array i64))]
  [ctx-addr : i64]
  [slot : i64]
  [val : ir.CompilerIrValue]
  [ty : ast.AstType]) : unit
  (let
    [ptr-v : i64 (ipa-next-var! nv)]
    (ir.compiler-ir-instr-builder-push!
      out
      (ir.CompilerIrInstr.Gep
        ptr-v
        (ir.CompilerIrValue.Var ctx-addr)
        (ir.CompilerIrValue.I64 slot)
        (ast.AstType.U64)))
    (ir.compiler-ir-instr-builder-push!
      out
      (ir.CompilerIrInstr.StorePtr (ir.CompilerIrValue.Var ptr-v) val ty))))

(define (ipa-emit-fat-word-store!
  [out : (&mut ir.CompilerIrInstrBuilder)]
  [nv : (&mut (__tl_dyn-array i64))]
  [ctx-addr : i64]
  [slot : i64]
  [arg : (& ir.CompilerIrValue)]
  [lane : i64]) : unit
  (when
    (>= slot 0)
    (let
      [w : i64 (ipa-next-var! nv)]
      [ty : ast.AstType
        (if (= lane 0)
          (ast.AstType.U64)
          (ast.AstType.I64))]
      (ir.compiler-ir-instr-builder-push!
        out
        (ir.CompilerIrInstr.Word
          w
          (ir.compiler-ir-clone-value arg)
          lane
          (ast.ty-node-persist (& ty))))
      (ipa-emit-store-slot! out nv ctx-addr slot (ir.CompilerIrValue.Var w) ty))))

;; ---------------------------------------------------------------------------
;; Phase 1: Deterministic Tarjan SCC over eligible functions (0..ecount-1)
;; ---------------------------------------------------------------------------
(defstruct IpaSccGraph
  (scc-of (__tl_dyn-array i64)) ;; indexed by eligible id 0..ecount-1
  (scc-count i64)
  (scc-size (__tl_dyn-array i64))
  (has-self-edge (__tl_dyn-array bool)))

(define (ipa-fn-scc-id
  [fn-elig-idx : (& (__tl_dyn-array i64))]
  [scc-of : (& (__tl_dyn-array i64))]
  [f : i64]) : i64
  (let
    [e : i64
      (if (>= f 0)
        (array-ref fn-elig-idx f)
        -1)]
    (if (>= e 0)
      (array-ref scc-of e)
      -1)))

(define (ipa-scc-build
  [functions : (& ir.CompilerIrFunctionSeq)]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [fn-elig-idx : (& (__tl_dyn-array i64))]
  [elig-fn : (& (__tl_dyn-array i64))]
  [ecount : i64]) : IpaSccGraph
  (let
    [edge-off : (__tl_dyn-array i64) (__tl_make-array i64 (+ ecount 1))]
    [edge-dst : (__tl_dyn-array i64) (__tl_make-array i64 (+ (* ecount 2) 4))]
    [edge-len : i64 0]
    [seen : (__tl_dyn-array i64) (__tl_make-array i64 ecount)]
    [has-self : (__tl_dyn-array bool) (__tl_make-array bool ecount)]
    (for [ef (iterator.range 0 ecount)]
      (set! (array-ref edge-off ef) edge-len)
      (let
        [stamp : i64 (+ ef 1)]
        (match (ir.compiler-ir-function-seq-borrow
          functions
          (array-ref elig-fn ef))
          [(Function _ _ _ _ blocks _ _)
            (match blocks
              [(Array seq)
                (for [b (iterator.range 0 seq.len)]
                  (match (ir.compiler-ir-block-seq-borrow seq b)
                    [(Block _ instrs)
                      (for [i (iterator.range 0 instrs.len)]
                        (let
                          [cid : i64
                            (match (ir.compiler-ir-instr-seq-borrow instrs i)
                              [(or (Call _ cname args _)
                                   (TailCall cname args _))
                                (if (ipa-pack-call-args-non-sret? args)
                                  (ir.compiler-ir-symbol-id cname)
                                  -1)]
                              [_ -1])]
                          (when
                            (>= cid 0)
                            (let
                              [g : i64
                                (ipa_i64_map.get-value-or fn-id-to-idx cid -1)]
                              (when
                                (>= g 0)
                                (let
                                  [eg : i64 (array-ref fn-elig-idx g)]
                                  (when
                                    (>= eg 0)
                                    (when
                                      (= eg ef)
                                      (set! (array-ref has-self ef) true))
                                    (when
                                      (!= (array-ref seen eg) stamp)
                                      (set! (array-ref seen eg) stamp)
                                      (ipa-arr-push! i64 edge-dst edge-len eg)))))))))]))])])))
    (set! (array-ref edge-off ecount) edge-len)
    ;; Iterative Tarjan SCC over 0..ecount-1.
    (let
      [index-of : (__tl_dyn-array i64) (__tl_make-array i64 ecount)]
      [lowlink : (__tl_dyn-array i64) (__tl_make-array i64 ecount)]
      [on-stack : (__tl_dyn-array bool) (__tl_make-array bool ecount)]
      [tstack : (__tl_dyn-array i64) (__tl_make-array i64 ecount)]
      [ttop : i64 0]
      [cnode : (__tl_dyn-array i64) (__tl_make-array i64 ecount)]
      [cedge : (__tl_dyn-array i64) (__tl_make-array i64 ecount)]
      [ctop : i64 0]
      [next-idx : i64 0]
      [scc-of : (__tl_dyn-array i64) (__tl_make-array i64 ecount)]
      [scc-size : (__tl_dyn-array i64) (__tl_make-array i64 ecount)]
      [scc-count : i64 0]
      (for [i (iterator.range 0 ecount)]
        (set! (array-ref index-of i) -1)
        (set! (array-ref scc-of i) -1))
      (for [start (iterator.range 0 ecount)]
        (when
          (< (array-ref index-of start) 0)
          (set! (array-ref index-of start) next-idx)
          (set! (array-ref lowlink start) next-idx)
          (+= next-idx 1)
          (set! (array-ref tstack ttop) start)
          (+= ttop 1)
          (set! (array-ref on-stack start) true)
          (set! (array-ref cnode 0) start)
          (set! (array-ref cedge 0) (array-ref edge-off start))
          (set! ctop 1)
          (while (> ctop 0)
            (let
              [u : i64 (array-ref cnode (- ctop 1))]
              [e : i64 (array-ref cedge (- ctop 1))]
              (if (< e (array-ref edge-off (+ u 1)))
                (begin
                  (set! (array-ref cedge (- ctop 1)) (+ e 1))
                  (let
                    [v : i64 (array-ref edge-dst e)]
                    (cond
                      [(< (array-ref index-of v) 0)
                        (set! (array-ref index-of v) next-idx)
                        (set! (array-ref lowlink v) next-idx)
                        (+= next-idx 1)
                        (set! (array-ref tstack ttop) v)
                        (+= ttop 1)
                        (set! (array-ref on-stack v) true)
                        (set! (array-ref cnode ctop) v)
                        (set! (array-ref cedge ctop) (array-ref edge-off v))
                        (+= ctop 1)]
                      [(and
                          (array-ref on-stack v)
                          (< (array-ref index-of v) (array-ref lowlink u)))
                        (set! (array-ref lowlink u) (array-ref index-of v))]
                      [else unit])))
                (begin
                  (-= ctop 1)
                  (when
                    (> ctop 0)
                    (let
                      [pu : i64 (array-ref cnode (- ctop 1))]
                      (when
                        (< (array-ref lowlink u) (array-ref lowlink pu))
                        (set! (array-ref lowlink pu) (array-ref lowlink u)))))
                  (when
                    (= (array-ref lowlink u) (array-ref index-of u))
                    (let
                      [sz : i64 0]
                      [done? : bool false]
                      (while (and (not done?) (> ttop 0))
                        (-= ttop 1)
                        (let
                          [w : i64 (array-ref tstack ttop)]
                          (set! (array-ref on-stack w) false)
                          (set! (array-ref scc-of w) scc-count)
                          (+= sz 1)
                          (when (= w u) (set! done? true))))
                      (set! (array-ref scc-size scc-count) sz)
                      (+= scc-count 1)))))))))
      (IpaSccGraph scc-of scc-count scc-size has-self))))

;; ---------------------------------------------------------------------------
;; Pack plan representation (param tables sized by eligible-count)
;; ---------------------------------------------------------------------------
(defstruct IpaPackPlan
  (fn-elig-idx (__tl_dyn-array i64))
  (fn-kind (__tl_dyn-array i64))
  (fn-mask (__tl_dyn-array i64))
  (fn-scc (__tl_dyn-array i64))
  (fn-clone-sym (__tl_dyn-array i64))
  (fn-slot-count (__tl_dyn-array i64))
  (param-slot0 (__tl_dyn-array i64))
  (param-slot1 (__tl_dyn-array i64))
  (param-word-only (__tl_dyn-array bool))
  (packed-count i64))

(define (ipa-plan-base [plan : (& IpaPackPlan)] [f : i64]) : i64
  (* (array-ref plan.fn-elig-idx f) ipa-pack-max-params))

(define (ipa-plan-slot0 [plan : (& IpaPackPlan)] [f : i64] [p : i64]) : i64
  (array-ref plan.param-slot0 (+ (ipa-plan-base plan f) p)))

(define (ipa-plan-slot1 [plan : (& IpaPackPlan)] [f : i64] [p : i64]) : i64
  (array-ref plan.param-slot1 (+ (ipa-plan-base plan f) p)))

(define (ipa-plan-word-only? [plan : (& IpaPackPlan)] [f : i64] [p : i64]) : bool
  (array-ref plan.param-word-only (+ (ipa-plan-base plan f) p)))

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
  [fn-elig-idx : (& (__tl_dyn-array i64))]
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
                  [intra? : bool
                    (if (< skip-scc-id 0)
                      false
                      (match instr
                        [(or (Call _ cname _ _) (TailCall cname _ _))
                          (=
                            (ipa-fn-scc-id
                              fn-elig-idx
                              scc-of
                              (ipa_i64_map.get-value-or
                                fn-id-to-idx
                                (ir.compiler-ir-symbol-id cname)
                                -1))
                            skip-scc-id)]
                        [_ false]))]
                  (unless
                    intra?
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

;; Shared slot-assignment helper for one packed parameter (kind 1 or 2).
(define (ipa-assign-one-param-slots!
  [kind : i64]
  [use-any? : bool]
  [w0? : bool]
  [w1? : bool]
  [non-word? : bool]
  [slot0-arr : (&mut (__tl_dyn-array i64))]
  [slot1-arr : (&mut (__tl_dyn-array i64))]
  [idx : i64]
  [slot : i64]) : i64
  (cond
    [(= kind 1)
      (if use-any?
        (begin
          (set! (array-ref slot0-arr idx) slot)
          (+ slot 1))
        slot)]
    [(= kind 2)
      (if (not non-word?)
        (let
          [next : i64 slot]
          (when w0? (set! (array-ref slot0-arr idx) next) (+= next 1))
          (when w1? (set! (array-ref slot1-arr idx) next) (+= next 1))
          next)
        (if use-any?
          (begin
            (set! (array-ref slot0-arr idx) slot)
            (set! (array-ref slot1-arr idx) (+ slot 1))
            (+ slot 2))
          slot))]
    [else slot]))

(define (ipa-commit-single-fn-plan!
  [bases : i64]
  [params : (& ir.CompilerIrParamSeq)]
  [puses : (& IpaParamUses)]
  [mask : i64]
  [kind-tag : i64]
  [scc-id : i64]
  [f : i64]
  [plan : (&mut IpaPackPlan)]) : unit
  (let
    [slot : i64 0]
    [base : i64 (ipa-plan-base (& plan) f)]
    (for [p (iterator.range 0 params.len)]
      (when
        (ipa-mask-has? mask p)
        (let
          [kind : i64 (ipa-param-kind-at bases params p)]
          [non-w? : bool (array-ref puses.non-word-used p)]
          (when
            (= kind 2)
            (set! (array-ref plan.param-word-only (+ base p)) (not non-w?)))
          (set!
            slot
            (ipa-assign-one-param-slots!
              kind
              (array-ref puses.use-any p)
              (array-ref puses.word0-used p)
              (array-ref puses.word1-used p)
              non-w?
              (&mut plan.param-slot0)
              (&mut plan.param-slot1)
              (+ base p)
              slot)))))
    (when
      (and (>= slot 1) (<= slot ipa-pack-max-slots))
      (set! (array-ref plan.fn-kind f) kind-tag)
      (set! (array-ref plan.fn-mask f) mask)
      (set! (array-ref plan.fn-scc f) scc-id)
      (set! (array-ref plan.fn-slot-count f) slot)
      (+= plan.packed-count 1))))

;; ---------------------------------------------------------------------------
;; Phase 1b: Analyze recursive SCCs (self-recursive & mutual SCCs)
;; ---------------------------------------------------------------------------
(define (ipa-analyze-self-scc!
  [bases : i64]
  [functions : (& functions ir.CompilerIrFunctionSeq)]
  [packable-mask : (& (__tl_dyn-array i64))]
  [f : i64]
  [scc-id : i64]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [scc-of : (& (__tl_dyn-array i64))]
  [build-cfg-loops : (-> (& ir.CompilerIrBlockList) IpaCfgLoops)]
  [plan : (&mut IpaPackPlan)]) : unit
  (match (ir.compiler-ir-function-seq-borrow functions f)
    [(Function fname params _ vars blocks _ _)
      (let
        [inv-mask : i64 (array-ref packable-mask f)]
        [ok? : bool (> inv-mask 0)]
        [self-calls : i64 0]
        [has-tail? : bool false]
        [first-blk : i64 -1]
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
                          (+= self-calls 1)
                          (when (< first-blk 0) (set! first-blk b))
                          (match (ir.compiler-ir-instr-seq-borrow instrs i)
                            [(TailCall _ _ _) (set! has-tail? true)]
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
                                  (unless
                                    (match (ipa-pack-call-arg-borrow args p)
                                      [(Var av) (= av pv)]
                                      [_ false])
                                    (set!
                                      inv-mask
                                      (bit-and
                                        inv-mask
                                        (bit-not (ipa-mask-bit p))))))))))]
                      [_ unit]))]))])
        ;; Require fan-out/iterative recursion (2+ sites, TailCall, or in loop).
        (when
          (and ok? (= self-calls 1) (not has-tail?))
          (let
            [cfg : IpaCfgLoops (build-cfg-loops blocks)]
            (when
              (or
                (< first-blk 0)
                (>= first-blk cfg.bcount)
                (< (array-ref cfg.innermost first-blk) 0))
              (set! ok? false))))
        (when
          (and ok? (> self-calls 0) (ipa-pack-mask-ok? bases params inv-mask))
          (let
            [puses : IpaParamUses
              (ipa-scan-param-uses
                params
                vars
                blocks
                scc-id
                fn-id-to-idx
                (& plan.fn-elig-idx)
                scc-of)]
            (ipa-commit-single-fn-plan!
              bases
              params
              (& puses)
              inv-mask
              ipa-pack-kind-scc
              scc-id
              f
              plan))))]))

;; Scan one mutual-SCC member `mf` for intra-SCC calls: when `discover?` is true,
;; align newly visited callees and push onto BFS queue; otherwise verify edges.
(define (ipa-mutual-scc-scan-member!
  [bases : i64]
  [functions : (& functions ir.CompilerIrFunctionSeq)]
  [packable-mask : (& (__tl_dyn-array i64))]
  [scc-id : i64]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [fn-elig-idx : (& (__tl_dyn-array i64))]
  [scc-of : (& (__tl_dyn-array i64))]
  [mpos : (& ipa_i64_map.Map)]
  [f : i64]
  [mf : i64]
  [k : i64]
  [discover? : bool]
  [cand-alive : (&mut (__tl_dyn-array bool))]
  [map-p : (&mut (__tl_dyn-array i64))]
  [visited : (&mut (__tl_dyn-array bool))]
  [queue : (&mut (__tl_dyn-array i64))]
  [qtail : (&mut (__tl_dyn-array i64))]) : bool
  (match (ir.compiler-ir-function-seq-borrow functions f)
    [(Function _ f-params _ _ f-blocks _ _)
      (match f-blocks
        [(Array seq)
          (for [b (iterator.range 0 seq.len)]
            (match (ir.compiler-ir-block-seq-borrow seq b)
              [(Block _ instrs)
                (for [i (iterator.range 0 instrs.len)]
                  (match (ir.compiler-ir-instr-seq-borrow instrs i)
                    [(or (Call _ cname args _) (TailCall cname args _))
                      (let
                        [g : i64
                          (ipa_i64_map.get-value-or
                            fn-id-to-idx
                            (ir.compiler-ir-symbol-id cname)
                            -1)]
                        (when
                          (= (ipa-fn-scc-id fn-elig-idx scc-of g) scc-id)
                          (let
                            [mg : i64 (ipa_i64_map.get-value-or mpos g -1)]
                            (match (ir.compiler-ir-function-seq-borrow
                              functions
                              g)
                              [(Function _ g-params _ _ _ _ _)
                                (when
                                  (or
                                    (< mg 0)
                                    (not (ipa-pack-call-args-non-sret? args))
                                    (!=
                                      (ir.compiler-ir-call-args-count args)
                                      g-params.len))
                                  (return false))
                                (if discover?
                                  (unless
                                    (array-ref visited mg)
                                    (let
                                      [g-mask : i64 (array-ref packable-mask g)]
                                      [used-g : i64 0]
                                      (for [j (iterator.range 0 k)]
                                        (when
                                          (array-ref cand-alive j)
                                          (let
                                            [fp : i64
                                              (array-ref map-p (+ (* mf k) j))]
                                            [fv : i64
                                              (ipa-pack-param-var f-params fp)]
                                            [found : i64 -1]
                                            (for [gp
                                              (iterator.range 0 g-params.len)]
                                              (when
                                                (and
                                                  (ipa-mask-has? g-mask gp)
                                                  (not
                                                    (ipa-mask-has? used-g gp)))
                                                (when
                                                  (and
                                                    (match (ipa-pack-call-arg-borrow
                                                      args
                                                      gp)
                                                      [(Var av) (= av fv)]
                                                      [_ false])
                                                    (match (ir.compiler-ir-param-seq-borrow
                                                      f-params
                                                      fp)
                                                      [(Param _ fty _)
                                                        (match (ir.compiler-ir-param-seq-borrow
                                                          g-params
                                                          gp)
                                                          [(Param _ gty _)
                                                            (ast.ast-type-eq-with-seg-bases?
                                                              bases
                                                              (ast.ty-node-persist
                                                                fty)
                                                              (ast.ty-node-persist
                                                                gty))])]))
                                                  (set! found gp)
                                                  (break))))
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
                                                    (ipa-mask-bit found))))
                                              (set!
                                                (array-ref cand-alive j)
                                                false)))))
                                      (set! (array-ref visited mg) true)
                                      (let
                                        [qt : i64 (array-ref qtail 0)]
                                        (set! (array-ref queue qt) mg)
                                        (set! (array-ref qtail 0) (+ qt 1)))))
                                  (for [j (iterator.range 0 k)]
                                    (when
                                      (array-ref cand-alive j)
                                      (let
                                        [fp : i64
                                          (array-ref map-p (+ (* mf k) j))]
                                        [gp : i64
                                          (array-ref map-p (+ (* mg k) j))]
                                        [fv : i64
                                          (ipa-pack-param-var f-params fp)]
                                        (unless
                                          (and
                                            (>= gp 0)
                                            (match (ipa-pack-call-arg-borrow
                                              args
                                              gp)
                                              [(Var av) (= av fv)]
                                              [_ false]))
                                          (set! (array-ref cand-alive j) false))))))]))))]
                    [_ unit]))]))])
      true]))

;; Mutually-recursive SCC (size >= 2): align packable parameters across all
;; members in `members[mstart .. mstart+mcount-1]`.
(define (ipa-analyze-mutual-scc!
  [bases : i64]
  [functions : (& functions ir.CompilerIrFunctionSeq)]
  [packable-mask : (& (__tl_dyn-array i64))]
  [scc-id : i64]
  [members : (& (__tl_dyn-array i64))]
  [mstart : i64]
  [mcount : i64]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [scc-of : (& (__tl_dyn-array i64))]
  [plan : (&mut IpaPackPlan)]) : unit
  (let
    [rep : i64 (array-ref members mstart)]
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
          (let
            [mpos : ipa_i64_map.Map
              (ipa_i64_map.with-capacity (+ (* mcount 2) 1))]
            [map-p : (__tl_dyn-array i64) (__tl_make-array i64 (* mcount k))]
            [visited : (__tl_dyn-array bool) (__tl_make-array bool mcount)]
            [queue : (__tl_dyn-array i64) (__tl_make-array i64 mcount)]
            [qtail : (__tl_dyn-array i64) (__tl_make-array i64 1)]
            [qhead : i64 0]
            (for [m (iterator.range 0 mcount)]
              (ipa_i64_map.insert-ref!
                (&mut mpos)
                (array-ref members (+ mstart m))
                m)
              (for [j (iterator.range 0 k)]
                (set! (array-ref map-p (+ (* m k) j)) -1)))
            (for [j (iterator.range 0 k)]
              (set! (array-ref map-p j) (array-ref cand-rep-p j)))
            (set! (array-ref visited 0) true)
            (set! (array-ref queue 0) 0)
            (set! (array-ref qtail 0) 1)
            ;; 1. BFS discovery.
            (while (< qhead (array-ref qtail 0))
              (let
                [mf : i64 (array-ref queue qhead)]
                (+= qhead 1)
                (unless
                  (ipa-mutual-scc-scan-member!
                    bases
                    functions
                    packable-mask
                    scc-id
                    fn-id-to-idx
                    (& plan.fn-elig-idx)
                    scc-of
                    (& mpos)
                    (array-ref members (+ mstart mf))
                    mf
                    k
                    true
                    (&mut cand-alive)
                    (&mut map-p)
                    (&mut visited)
                    (&mut queue)
                    (&mut qtail))
                  (return unit))))
            (when (!= (array-ref qtail 0) mcount) (return unit))
            ;; 2. Verify all intra-SCC edges.
            (for [mf (iterator.range 0 mcount)]
              (unless
                (ipa-mutual-scc-scan-member!
                  bases
                  functions
                  packable-mask
                  scc-id
                  fn-id-to-idx
                  (& plan.fn-elig-idx)
                  scc-of
                  (& mpos)
                  (array-ref members (+ mstart mf))
                  mf
                  k
                  false
                  (&mut cand-alive)
                  (&mut map-p)
                  (&mut visited)
                  (&mut queue)
                  (&mut qtail))
                (return unit)))
            ;; 3. Check surviving words and union liveness in a single scan.
            (let
              [rep-surv : i64 0]
              (for [j (iterator.range 0 k)]
                (when
                  (array-ref cand-alive j)
                  (set!
                    rep-surv
                    (bit-or rep-surv (ipa-mask-bit (array-ref cand-rep-p j))))))
              (unless
                (ipa-pack-mask-ok? bases rep-params rep-surv)
                (return unit)))
            (let
              [any-use : (__tl_dyn-array bool) (__tl_make-array bool k)]
              [any-w0 : (__tl_dyn-array bool) (__tl_make-array bool k)]
              [any-w1 : (__tl_dyn-array bool) (__tl_make-array bool k)]
              [any-whole : (__tl_dyn-array bool) (__tl_make-array bool k)]
              [member-non-word : (__tl_dyn-array bool)
                (__tl_make-array bool (* mcount k))]
              [cand-slot0 : (__tl_dyn-array i64) (__tl_make-array i64 k)]
              [cand-slot1 : (__tl_dyn-array i64) (__tl_make-array i64 k)]
              [slot : i64 0]
              (for [j (iterator.range 0 k)]
                (set! (array-ref cand-slot0 j) -1)
                (set! (array-ref cand-slot1 j) -1))
              (for [m (iterator.range 0 mcount)]
                (match (ir.compiler-ir-function-seq-borrow
                  functions
                  (array-ref members (+ mstart m)))
                  [(Function _ f-params _ f-vars f-blocks _ _)
                    (let
                      [puses : IpaParamUses
                        (ipa-scan-param-uses
                          f-params
                          f-vars
                          f-blocks
                          scc-id
                          fn-id-to-idx
                          (& plan.fn-elig-idx)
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
                              (set! (array-ref any-whole j) true)
                              (set!
                                (array-ref member-non-word (+ (* m k) j))
                                true))))))]))
              (for [j (iterator.range 0 k)]
                (when
                  (array-ref cand-alive j)
                  (set!
                    slot
                    (ipa-assign-one-param-slots!
                      (ipa-param-kind-at
                        bases
                        rep-params
                        (array-ref cand-rep-p j))
                      (array-ref any-use j)
                      (array-ref any-w0 j)
                      (array-ref any-w1 j)
                      (array-ref any-whole j)
                      (&mut cand-slot0)
                      (&mut cand-slot1)
                      j
                      slot))))
              (when (or (< slot 1) (> slot ipa-pack-max-slots)) (return unit))
              (for [m (iterator.range 0 mcount)]
                (let
                  [f : i64 (array-ref members (+ mstart m))]
                  [base : i64 (ipa-plan-base (& plan) f)]
                  [fmask : i64 0]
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
                          (not (array-ref member-non-word (+ (* m k) j)))))))
                  (set! (array-ref plan.fn-kind f) ipa-pack-kind-scc)
                  (set! (array-ref plan.fn-mask f) fmask)
                  (set! (array-ref plan.fn-scc f) scc-id)
                  (set! (array-ref plan.fn-slot-count f) slot)
                  (+= plan.packed-count 1))))))])))

;; ---------------------------------------------------------------------------
;; Phase 2: Loop-invariant call-site analysis + caller CFG/def cache (Case 2a)
;; ---------------------------------------------------------------------------
(defstruct IpaLoopSite
  (caller i64)
  (block i64)
  (instr i64)
  (callee i64)
  (inv-mask i64))

(defstruct IpaCallerCache
  (slot (__tl_dyn-array i64))
  (cfg (__tl_dyn-array IpaCfgLoops))
  (def-blk (__tl_dyn-array (__tl_dyn-array i64))))

(define (ipa-caller-has-tailcall-or-candidate?
  [blocks : (& ir.CompilerIrBlockList)]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [fn-elig-idx : (& (__tl_dyn-array i64))]
  [caller-idx : i64]) : i64
  (let
    [found? : bool false]
    (match blocks
      [(Array seq)
        (for [b (iterator.range 0 seq.len)]
          (match (ir.compiler-ir-block-seq-borrow seq b)
            [(Block _ instrs)
              (for [i (iterator.range 0 instrs.len)]
                (match (ir.compiler-ir-instr-seq-borrow instrs i)
                  [(or (TailCall _ _ _) (TailCallIndirect _ _ _)) (return -1)]
                  [(Call _ cname args call-ty)
                    (when
                      (and
                        (not (ipa-never-type? call-ty))
                        (ipa-pack-call-args-non-sret? args))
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
                            (>= (array-ref fn-elig-idx g) 0))
                          (set! found? true))))]
                  [_ unit]))]))])
    (if found?
      1
      0)))

;; Per-var single-def block map: -3 unseen, -2 multi/addr-taken, -1 param, >=0 blk.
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
          (set!
            (array-ref def-blk v)
            (if (= (array-ref def-blk v) -3)
              -1
              -2)))))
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
                    (set!
                      (array-ref def-blk dst)
                      (if (= (array-ref def-blk dst) -3)
                        b
                        -2)))
                  (match instr
                    [(AddrOf _ src _)
                      (when
                        (and (>= src 0) (< src vars))
                        (set! (array-ref def-blk src) -2))]
                    [_ unit])))]))])
    def-blk))

(define (ipa-arg-available-at?
  [cfg : (& IpaCfgLoops)]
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
        (if (< target-blk 0)
          (or (= d -1) (= d 0))
          (cond
            [(= d -1) true]
            [(< d 0) false]
            [else (ipa-cfg-dominates? cfg d target-blk)])))]
    [_ (and (= param-kind 1) (ipa-pack-const-value? arg))]))

(define (ipa-site-available-mask
  [bases : i64]
  [cfg : (& IpaCfgLoops)]
  [def-blk : (& (__tl_dyn-array i64))]
  [caller-vars : i64]
  [args : (& ir.CompilerIrCallArgs)]
  [callee-params : (& ir.CompilerIrParamSeq)]
  [pmask : i64]
  [target-blk : i64]) : i64
  (let
    [out : i64 0]
    (for [p (iterator.range 0 callee-params.len)]
      (when
        (and
          (ipa-mask-has? pmask p)
          (ipa-arg-available-at?
            cfg
            def-blk
            caller-vars
            (ipa-pack-call-arg-borrow args p)
            (ipa-param-kind-at bases callee-params p)
            target-blk))
        (set! out (bit-or out (ipa-mask-bit p)))))
    out))

(define (ipa-choose-caller-store-block
  [bases : i64]
  [cfg : (& IpaCfgLoops)]
  [def-blk : (& (__tl_dyn-array i64))]
  [caller-vars : i64]
  [call-blk : i64]
  [args : (& ir.CompilerIrCallArgs)]
  [callee-params : (& ir.CompilerIrParamSeq)]
  [pack-mask : i64]) : i64
  (let
    [lin : i64 (array-ref cfg.innermost call-blk)]
    (when (< lin 0) (return -1))
    (when
      (and
        (< (array-ref cfg.innermost 0) 0)
        (=
          (ipa-site-available-mask
            bases
            cfg
            def-blk
            caller-vars
            args
            callee-params
            pack-mask
            -1)
          pack-mask))
      (return 0))
    (let
      [cur : i64 lin]
      [best-pre : i64 -1]
      (while (>= cur 0)
        (let
          [pre : i64 (array-ref cfg.loop-preheader cur)]
          (when
            (and
              (>= pre 0)
              (not (ipa-loops-contains? cfg cur pre))
              (=
                (ipa-site-available-mask
                  bases
                  cfg
                  def-blk
                  caller-vars
                  args
                  callee-params
                  pack-mask
                  pre)
                pack-mask))
            (set! best-pre pre)))
        (set! cur (array-ref cfg.loop-parent cur)))
      best-pre)))

;; Update [best-inv, inner-words] for one candidate store block (`pre`, or -1 for entry).
(define (ipa-try-site-level!
  [bases : i64]
  [cfg : (& IpaCfgLoops)]
  [def-blk : (& (__tl_dyn-array i64))]
  [c-vars : i64]
  [args : (& ir.CompilerIrCallArgs)]
  [f-params : (& ir.CompilerIrParamSeq)]
  [pmask : i64]
  [total-gp : i64]
  [target-blk : i64]
  [best-state : (&mut (__tl_dyn-array i64))]) : unit
  (let
    [linv : i64
      (ipa-site-available-mask
        bases
        cfg
        def-blk
        c-vars
        args
        f-params
        pmask
        target-blk)]
    [lw : i64 (ipa-pack-mask-words bases f-params linv)]
    [lgp : i64 (ipa-pack-mask-gp-words bases f-params linv)]
    (when
      (and (>= lw ipa-pack-min-packed-words) (>= lgp 2))
      (let
        [iw : i64 (array-ref best-state 1)]
        (if (= iw 0)
          (begin
            (set! (array-ref best-state 0) linv)
            (set! (array-ref best-state 1) lw))
          (when
            (or (<= (+ (- total-gp lgp) 1) 6) (>= (* lw 2) iw))
            (set! (array-ref best-state 0) linv)))))))

(define (ipa-best-loop-site-mask
  [bases : i64]
  [cfg : (& IpaCfgLoops)]
  [def-blk : (& (__tl_dyn-array i64))]
  [c-vars : i64]
  [lin : i64]
  [args : (& ir.CompilerIrCallArgs)]
  [f-params : (& ir.CompilerIrParamSeq)]
  [pmask : i64]) : i64
  (let
    [total-gp : i64 (ipa-pack-function-gp-words bases f-params)]
    [state : (__tl_dyn-array i64) (__tl_make-array i64 2)]
    [cur-l : i64 lin]
    (while (>= cur-l 0)
      (let
        [pre : i64 (array-ref cfg.loop-preheader cur-l)]
        (when
          (and (>= pre 0) (not (ipa-loops-contains? cfg cur-l pre)))
          (ipa-try-site-level!
            bases
            cfg
            def-blk
            c-vars
            args
            f-params
            pmask
            total-gp
            pre
            (&mut state))))
      (set! cur-l (array-ref cfg.loop-parent cur-l)))
    (when
      (< (array-ref cfg.innermost 0) 0)
      (ipa-try-site-level!
        bases
        cfg
        def-blk
        c-vars
        args
        f-params
        pmask
        total-gp
        -1
        (&mut state)))
    (let
      [best : i64 (array-ref state 0)]
      (if (and
        (!= best 0)
        (or
          (not (array-ref cfg.has-child lin))
          (>=
            (ipa-pack-mask-words bases f-params best)
            ipa-pack-outer-loop-min-words)))
        best
        0))))

;; Pick best pack mask for callee `f` from its bucketed sites (deduped masks).
(define (ipa-commit-loop-callee!
  [bases : i64]
  [functions : (& ir.CompilerIrFunctionSeq)]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [sites : (& (__tl_dyn-array IpaLoopSite))]
  [bucket-idx : (& (__tl_dyn-array i64))]
  [start : i64]
  [end : i64]
  [f : i64]
  [dummy-scc : (& (__tl_dyn-array i64))]
  [plan : (&mut IpaPackPlan)]) : unit
  (let
    [inter : i64 (array-ref sites (array-ref bucket-idx start)).inv-mask]
    (for [k (iterator.range (+ start 1) end)]
      (set!
        inter
        (bit-and inter (array-ref sites (array-ref bucket-idx k)).inv-mask)))
    (match (ir.compiler-ir-function-seq-borrow functions f)
      [(Function _ f-params _ f-vars f-blocks _ _)
        (let
          [chosen : i64 0]
          (if (ipa-pack-mask-ok? bases f-params inter)
            (set! chosen inter)
            (let
              [cnt : i64 (- end start)]
              [umap : ipa_i64_map.Map
                (ipa_i64_map.with-capacity (+ (* cnt 2) 1))]
              [umasks : (__tl_dyn-array i64) (__tl_make-array i64 cnt)]
              [ufreq : (__tl_dyn-array i64) (__tl_make-array i64 cnt)]
              [ucnt : i64 0]
              [best-score : i64 0]
              (for [k (iterator.range start end)]
                (let
                  [m : i64 (array-ref sites (array-ref bucket-idx k)).inv-mask]
                  [u : i64 (ipa_i64_map.get-value-or (& umap) m -1)]
                  (if (>= u 0)
                    (set! (array-ref ufreq u) (+ (array-ref ufreq u) 1))
                    (begin
                      (ipa_i64_map.insert-ref! (&mut umap) m ucnt)
                      (set! (array-ref umasks ucnt) m)
                      (set! (array-ref ufreq ucnt) 1)
                      (+= ucnt 1)))))
              (for [u1 (iterator.range 0 ucnt)]
                (let
                  [cand : i64 (array-ref umasks u1)]
                  [cw : i64 (ipa-pack-mask-words bases f-params cand)]
                  [matches : i64 0]
                  (for [u2 (iterator.range 0 ucnt)]
                    (when
                      (= (bit-and (array-ref umasks u2) cand) cand)
                      (+= matches (array-ref ufreq u2))))
                  (let
                    [score : i64 (* matches cw)]
                    (when
                      (> score best-score)
                      (set! best-score score)
                      (set! chosen cand)))))))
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
                  (& plan.fn-elig-idx)
                  dummy-scc)]
              (ipa-commit-single-fn-plan!
                bases
                f-params
                (& puses)
                chosen
                ipa-pack-kind-loop
                -1
                f
                plan))))])))

(define (ipa-analyze-loop-sites!
  [bases : i64]
  [functions : (& functions ir.CompilerIrFunctionSeq)]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [packable-mask : (& (__tl_dyn-array i64))]
  [build-cfg-loops : (-> (& ir.CompilerIrBlockList) IpaCfgLoops)]
  [plan : (&mut IpaPackPlan)]) : IpaCallerCache
  (let
    [n : i64 functions.len]
    [cache-slot : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    [cand-count : i64 0]
    (for [c (iterator.range 0 n)]
      (match (ir.compiler-ir-function-seq-borrow functions c)
        [(Function _ _ _ _ c-blocks _ _)
          (if (and
            (=
              (ipa-caller-has-tailcall-or-candidate?
                c-blocks
                fn-id-to-idx
                (& plan.fn-elig-idx)
                c)
              1)
            (not (ipa-entry-starts-with-phi? c-blocks)))
            (begin
              (set! (array-ref cache-slot c) -1)
              (+= cand-count 1))
            (set! (array-ref cache-slot c) -2))]))
    (let
      [cache-cfg : (__tl_dyn-array IpaCfgLoops)
        (__tl_make-array IpaCfgLoops cand-count)]
      [cache-def : (__tl_dyn-array (__tl_dyn-array i64))
        (__tl_make-array (__tl_dyn-array i64) cand-count)]
      [cache-len : i64 0]
      [sites : (__tl_dyn-array IpaLoopSite) (__tl_make-array IpaLoopSite 16)]
      [site-count : i64 0]
      (for [c (iterator.range 0 n)]
        (when
          (= (array-ref cache-slot c) -1)
          (match (ir.compiler-ir-function-seq-borrow functions c)
            [(Function _ c-params _ c-vars c-blocks _ _)
              (let
                [cfg : IpaCfgLoops (build-cfg-loops c-blocks)]
                (if (or (= cfg.loop-count 0) (ipa-cfg-entry-has-preds? (& cfg)))
                  (set! (array-ref cache-slot c) -2)
                  (let
                    [ci : i64 cache-len]
                    [def-blk : (__tl_dyn-array i64)
                      (ipa-build-def-blocks c-params c-vars c-blocks)]
                    (set! (array-ref cache-cfg ci) cfg)
                    (set! (array-ref cache-def ci) def-blk)
                    (set! (array-ref cache-slot c) ci)
                    (+= cache-len 1)
                    (match c-blocks
                      [(Array seq)
                        (let
                          [rcfg (& (array-ref cache-cfg ci))]
                          [rdef (& (array-ref cache-def ci))]
                          (for [b (iterator.range 0 seq.len)]
                            (let
                              [lin : i64 (array-ref rcfg.innermost b)]
                              (when
                                (>= lin 0)
                                (match (ir.compiler-ir-block-seq-borrow seq b)
                                  [(Block _ instrs)
                                    (for [i (iterator.range 0 instrs.len)]
                                      (match (ir.compiler-ir-instr-seq-borrow
                                        instrs
                                        i)
                                        [(Call _ cname args call-ty)
                                          (when
                                            (and
                                              (not (ipa-never-type? call-ty))
                                              (ipa-pack-call-args-non-sret?
                                                args))
                                            (let
                                              [f : i64
                                                (ipa_i64_map.get-value-or
                                                  fn-id-to-idx
                                                  (ir.compiler-ir-symbol-id
                                                    cname)
                                                  -1)]
                                              (when
                                                (and
                                                  (>= f 0)
                                                  (!= f c)
                                                  (>=
                                                    (array-ref
                                                      plan.fn-elig-idx
                                                      f)
                                                    0)
                                                  (=
                                                    (array-ref plan.fn-kind f)
                                                    ipa-pack-kind-none))
                                                (match (ir.compiler-ir-function-seq-borrow
                                                  functions
                                                  f)
                                                  [(Function
                                                      _
                                                      f-params
                                                      _
                                                      _
                                                      _
                                                      _
                                                      _)
                                                    (when
                                                      (=
                                                        (ir.compiler-ir-call-args-count
                                                          args)
                                                        f-params.len)
                                                      (let
                                                        [best : i64
                                                          (ipa-best-loop-site-mask
                                                            bases
                                                            rcfg
                                                            rdef
                                                            c-vars
                                                            lin
                                                            args
                                                            f-params
                                                            (array-ref
                                                              packable-mask
                                                              f))]
                                                        (when
                                                          (!= best 0)
                                                          (ipa-arr-push!
                                                            IpaLoopSite
                                                            sites
                                                            site-count
                                                            (IpaLoopSite
                                                              c
                                                              b
                                                              i
                                                              f
                                                              best)))))]))))]
                                        [_ unit]))])))))]))))])))
      (when
        (> site-count 0)
        (let
          [callee-cnt : (__tl_dyn-array i64) (__tl_make-array i64 n)]
          [callee-off : (__tl_dyn-array i64) (__tl_make-array i64 (+ n 1))]
          [callee-cur : (__tl_dyn-array i64) (__tl_make-array i64 n)]
          [bucket-idx : (__tl_dyn-array i64) (__tl_make-array i64 site-count)]
          [dummy-scc : (__tl_dyn-array i64) (__tl_make-array i64 0)]
          [acc : i64 0]
          (for [s (iterator.range 0 site-count)]
            (let
              [f : i64 (array-ref sites s).callee]
              (set! (array-ref callee-cnt f) (+ (array-ref callee-cnt f) 1))))
          (for [f (iterator.range 0 n)]
            (set! (array-ref callee-off f) acc)
            (set! (array-ref callee-cur f) acc)
            (+= acc (array-ref callee-cnt f)))
          (set! (array-ref callee-off n) acc)
          (for [s (iterator.range 0 site-count)]
            (let
              [f : i64 (array-ref sites s).callee]
              [at : i64 (array-ref callee-cur f)]
              (set! (array-ref bucket-idx at) s)
              (set! (array-ref callee-cur f) (+ at 1))))
          (for [f (iterator.range 0 n)]
            (when
              (> (array-ref callee-cnt f) 0)
              (ipa-commit-loop-callee!
                bases
                functions
                fn-id-to-idx
                (& sites)
                (& bucket-idx)
                (array-ref callee-off f)
                (array-ref callee-off (+ f 1))
                f
                (& dummy-scc)
                plan)))))
      (IpaCallerCache cache-slot cache-cfg cache-def))))

;; ---------------------------------------------------------------------------
;; Phase 3: Build F__ipa_pack clones (with NCD-outside-loops unpack) & wrappers
;; ---------------------------------------------------------------------------
(define (ipa-mint-clone-symbol
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [used-syms : (&mut ipa_i64_map.Map)]
  [orig-sym : i64]) : i64
  (let
    [base : String
      (str_cat.str-cat (ir.compiler-ir-symbol-text orig-sym) "__ipa_pack")]
    [cand : i64 (ir.compiler-ir-symbol-mint! (& base))]
    [cid : i64 (ir.compiler-ir-symbol-id cand)]
    (when
      (and
        (< (ipa_i64_map.get-value-or fn-id-to-idx cid -1) 0)
        (not (ipa_i64_map.contains? (& used-syms) cid)))
      (ipa_i64_map.insert-ref! used-syms cid 1)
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
          [sid : i64 (ir.compiler-ir-symbol-id sym)]
          (when
            (and
              (< (ipa_i64_map.get-value-or fn-id-to-idx sid -1) 0)
              (not (ipa_i64_map.contains? (& used-syms) sid)))
            (ipa_i64_map.insert-ref! used-syms sid 1)
            (return sym)))
        (+= suffix 1)))
    cand))

(define (ipa-prepend-no-pred-entry
  [cfg : (& IpaCfgLoops)]
  [blocks : ir.CompilerIrBlockList]) : ir.CompilerIrBlockList
  (match (& blocks)
    [(Array seq)
      (when (<= seq.len 0) (return blocks))
      (let
        [entry-lbl : i64 (array-ref cfg.labels 0)]
        [pre-str : String
          (str_cat.str-cat (ir.compiler-ir-label-text entry-lbl) "__ipa_entry")]
        [pre-lbl : i64 (ir.compiler-ir-label (& pre-str))]
        [k : i64 1]
        (while (>= (ipa-cfg-label-id cfg pre-lbl) 0)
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
          (ir.compiler-ir-block-builder-to-list out)))]))

(define (ipa-rewrite-intra-scc-blocks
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
                [out : ir.CompilerIrInstrBuilder
                  (ir.compiler-ir-instr-builder-with-capacity instrs.len)]
                (for [i (iterator.range 0 instrs.len)]
                  (let
                    [instr (ir.compiler-ir-instr-seq-borrow instrs i)]
                    [rewrote? : bool false]
                    (match instr
                      [(or (Call _ cname args _) (TailCall cname args _))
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
                                [nargs : ir.CompilerIrCallArgs
                                  (ipa-pack-call-args
                                    ctx-var
                                    (array-ref plan.fn-mask g)
                                    args)]
                                [csym : i64 (array-ref plan.fn-clone-sym g)]
                                (match instr
                                  [(Call dst _ _ ty)
                                    (ir.compiler-ir-instr-builder-push!
                                      (&mut out)
                                      (ir.CompilerIrInstr.Call
                                        dst
                                        csym
                                        nargs
                                        (ast.ty-node-persist ty)))]
                                  [(TailCall _ _ ty)
                                    (ir.compiler-ir-instr-builder-push!
                                      (&mut out)
                                      (ir.CompilerIrInstr.TailCall
                                        csym
                                        nargs
                                        (ast.ty-node-persist ty)))]
                                  [_ unit])
                                (set! rewrote? true)))))]
                      [_ unit])
                    (unless
                      rewrote?
                      (ir.compiler-ir-instr-builder-push!
                        (&mut out)
                        (ir.compiler-ir-instr-seq-ref instrs i)))))
                (ir.compiler-ir-block-builder-push!
                  (&mut out-blocks)
                  (ir.CompilerIrBlock.Block
                    lbl
                    (ir.compiler-ir-instr-builder-to-seq out))))]))
        (ir.compiler-ir-block-builder-to-list out-blocks))]))

(define (ipa-ncd-add [cfg : (& IpaCfgLoops)] [cur : i64] [use-blk : i64]) : i64
  (if (or
    (< use-blk 0)
    (>= use-blk cfg.bcount)
    (< (array-ref cfg.rpo-num use-blk) 0))
    0
    (if (< cur 0)
      use-blk
      (ipa-cfg-intersect cfg cur use-blk))))

(define (ipa-lift-out-of-loops [cfg : (& IpaCfgLoops)] [place : i64]) : i64
  (let
    [cur : i64 place]
    [steps : i64 0]
    (while (and
      (> cur 0)
      (>= (array-ref cfg.innermost cur) 0)
      (< steps cfg.bcount))
      (let
        [h : i64 (array-ref cfg.loop-header (array-ref cfg.innermost cur))]
        [next : i64 (array-ref cfg.idom h)]
        (set!
          cur
          (if (or (< next 0) (= next cur))
            0
            next)))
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
                      (and (>= p 0) (>= (array-ref blk-mat p) 0))
                      (ir.compiler-ir-instr-rewrite-use!
                        rw
                        u
                        (ir.CompilerIrValue.Var (array-ref blk-mat p)))))))))))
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
                [out : ir.CompilerIrInstrBuilder
                  (ir.compiler-ir-instr-builder-with-capacity instrs.len)]
                (for [i (iterator.range 0 instrs.len)]
                  (let
                    [instr : ir.CompilerIrInstr
                      (ir.compiler-ir-instr-seq-ref instrs i)]
                    (ir.compiler-ir-instr-builder-push!
                      (&mut out)
                      (match (& instr)
                        [(AddrOf dst src words)
                          (ir.CompilerIrInstr.AddrOf
                            (if (and (>= dst 0) (< dst old-vars))
                              (array-ref vmap dst)
                              dst)
                            (if (and (>= src 0) (< src old-vars))
                              (array-ref vmap src)
                              src)
                            words)]
                        [_
                          (ir.compiler-ir-instr-rewrite-begin!
                            (&mut rw)
                            (& instr))
                          (let
                            [dst : i64 (ir.compiler-ir-instr-dst (& instr))]
                            (when
                              (and
                                (>= dst 0)
                                (< dst old-vars)
                                (!= (array-ref vmap dst) dst))
                              (ir.compiler-ir-instr-rewrite-def!
                                (&mut rw)
                                (array-ref vmap dst))))
                          (for [u (iterator.range 0 rw.uses.len)]
                            (let
                              [use : ir.CompilerIrUse
                                (ir.compiler-ir-instr-rewrite-use-at (& rw) u)]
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
                                      (&mut rw)
                                      u
                                      (ir.CompilerIrValue.Var rep)))))))
                          (ir.compiler-ir-instr-rewrite-finish (&mut rw) instr)]))))
                (ir.compiler-ir-block-builder-push!
                  (&mut out-blocks)
                  (ir.CompilerIrBlock.Block
                    lbl
                    (ir.compiler-ir-instr-builder-to-seq out))))]))
        (ir.compiler-ir-block-builder-to-list out-blocks))]))

(defstruct IpaWordSite
  (dst i64)
  (p i64)
  (lane i64))

;; Unpack placement info for a clone (3-stride: idx = p*3 + {0:main, 1:w0, 2:w1}).
(defstruct IpaClonePlan
  (place (__tl_dyn-array i64))
  (remat-main (__tl_dyn-array bool))
  (w-var (__tl_dyn-array i64)) ;; 2-stride: p*2 + lane
  (global-subst (__tl_dyn-array i64)))

(define (ipa-clone-analyze-unpack
  [plan : (& IpaPackPlan)]
  [cfg : (& IpaCfgLoops)]
  [body : (& body ir.CompilerIrBlockList)]
  [new-params : (& ir.CompilerIrParamSeq)]
  [var-to-p : (& (__tl_dyn-array i64))]
  [f : i64]
  [np : i64]
  [vars : i64]
  [nv : (&mut (__tl_dyn-array i64))]) : IpaClonePlan
  (let
    [mask : i64 (array-ref plan.fn-mask f)]
    [slot-count : i64 (array-ref plan.fn-slot-count f)]
    [is-loop-kind? : bool (= (array-ref plan.fn-kind f) ipa-pack-kind-loop)]
    [addr-taken : (__tl_dyn-array bool) (__tl_make-array bool (+ vars 1))]
    [def-count : (__tl_dyn-array i64) (__tl_make-array i64 (+ vars 1))]
    [loop-has-call : (__tl_dyn-array bool)
      (__tl_make-array bool (+ cfg.loop-count 1))]
    [has-call? : bool false]
    [place : (__tl_dyn-array i64) (__tl_make-array i64 (* np 3))]
    [in-cf : (__tl_dyn-array bool) (__tl_make-array bool (* np 3))]
    [in-loop : (__tl_dyn-array bool) (__tl_make-array bool (* np 3))]
    [has-phi : (__tl_dyn-array bool) (__tl_make-array bool np)]
    [remat-main : (__tl_dyn-array bool) (__tl_make-array bool np)]
    [w-var : (__tl_dyn-array i64) (__tl_make-array i64 (* np 2))]
    [global-subst : (__tl_dyn-array i64) (__tl_make-array i64 (+ vars 1))]
    [word-sites : (__tl_dyn-array IpaWordSite) (__tl_make-array IpaWordSite 8)]
    [ws-len : i64 0]
    [uses : ir.CompilerIrUseList (ir.compiler-ir-use-list-new)]
    (for [i (iterator.range 0 (+ vars 1))]
      (set! (array-ref global-subst i) -1))
    (for [i (iterator.range 0 (* np 3))]
      (set! (array-ref place i) -1))
    (for [i (iterator.range 0 (* np 2))]
      (set! (array-ref w-var i) -1))
    ;; Mark params with def-count=2 so params never satisfy def-count==1.
    (for [p (iterator.range 0 new-params.len)]
      (let
        [pv : i64 (ipa-pack-param-var new-params p)]
        (when (and (>= pv 0) (< pv vars)) (set! (array-ref def-count pv) 2))))
    ;; Pass A: calls per loop, addr-taken vars, and per-var def-count.
    (match body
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
                    (set!
                      (array-ref def-count dst)
                      (+ (array-ref def-count dst) 1)))
                  (when
                    (ipa-instr-is-call? instr)
                    (set! has-call? true)
                    (let
                      [cur-l : i64 (array-ref cfg.innermost b)]
                      (while (>= cur-l 0)
                        (set! (array-ref loop-has-call cur-l) true)
                        (set! cur-l (array-ref cfg.loop-parent cur-l)))))
                  (match instr
                    [(AddrOf _ src _)
                      (when
                        (and (>= src 0) (< src vars))
                        (set! (array-ref addr-taken src) true))]
                    [_ unit])))]))])
    ;; Pass B: effective use blocks (Phi inputs attribute use to pred).
    (match body
      [(Array seq)
        (for [b (iterator.range 0 seq.len)]
          (let
            [lin : i64 (array-ref cfg.innermost b)]
            [in-l? : bool (>= lin 0)]
            [cf? : bool (and in-l? (not (array-ref loop-has-call lin)))]
            (match (ir.compiler-ir-block-seq-borrow seq b)
              [(Block _ instrs)
                (for [i (iterator.range 0 instrs.len)]
                  (let
                    [instr (ir.compiler-ir-instr-seq-borrow instrs i)]
                    (match instr
                      [(Phi _ inputs _)
                        (for [k (iterator.range 0 inputs.len)]
                          (let
                            [inp (ir.compiler-ir-phi-input-seq-borrow inputs k)]
                            (match (& inp.value)
                              [(Var uv)
                                (when
                                  (and (>= uv 0) (< uv vars))
                                  (let
                                    [p : i64 (array-ref var-to-p uv)]
                                    (when
                                      (>= p 0)
                                      (set! (array-ref has-phi p) true)
                                      (set!
                                        (array-ref place (* p 3))
                                        (ipa-ncd-add
                                          cfg
                                          (array-ref place (* p 3))
                                          (ipa-cfg-label-id cfg inp.label))))))]
                              [_ unit])))]
                      [(Word dst (Var src) lane _)
                        (when
                          (and (>= src 0) (< src vars))
                          (let
                            [p : i64 (array-ref var-to-p src)]
                            (when
                              (>= p 0)
                              (let
                                [wonly? : bool (ipa-plan-word-only? plan f p)]
                                [idx : i64
                                  (+
                                    (* p 3)
                                    (if wonly?
                                      (if (= lane 0)
                                        1
                                        2)
                                      0))]
                                (when in-l? (set! (array-ref in-loop idx) true))
                                (when cf? (set! (array-ref in-cf idx) true))
                                (set!
                                  (array-ref place idx)
                                  (ipa-ncd-add cfg (array-ref place idx) b))
                                (when
                                  (and
                                    wonly?
                                    (or (= lane 0) (= lane 1))
                                    (>= dst 0)
                                    (< dst vars)
                                    (= (array-ref def-count dst) 1)
                                    (not (array-ref addr-taken dst)))
                                  (ipa-arr-push!
                                    IpaWordSite
                                    word-sites
                                    ws-len
                                    (IpaWordSite dst p lane)))))))]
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
                                (let
                                  [idx : i64 (* p 3)]
                                  (when
                                    in-l?
                                    (set! (array-ref in-loop idx) true))
                                  (when cf? (set! (array-ref in-cf idx) true))
                                  (set!
                                    (array-ref place idx)
                                    (ipa-ncd-add cfg (array-ref place idx) b)))))))])))])))])
    ;; Decide hoist vs rematerialize across {0:main, 1:w0, 2:w1}.
    (for [p (iterator.range 0 np)]
      (when
        (ipa-mask-has? mask p)
        (for [sub (iterator.range 0 3)]
          (let
            [idx : i64 (+ (* p 3) sub)]
            (when
              (>= (array-ref place idx) 0)
              (if (or
                (not has-call?)
                (<= slot-count 6)
                (array-ref in-cf idx)
                (and is-loop-kind? (array-ref in-loop idx))
                (and (= sub 0) (array-ref has-phi p)))
                (begin
                  (set!
                    (array-ref place idx)
                    (ipa-lift-out-of-loops cfg (array-ref place idx)))
                  (when
                    (> sub 0)
                    (set!
                      (array-ref w-var (+ (* p 2) (- sub 1)))
                      (ipa-next-var! nv))))
                (begin
                  (set! (array-ref place idx) -1)
                  (when (= sub 0) (set! (array-ref remat-main p) true)))))))))
    ;; Direct var substitution ONLY for single-def non-param non-addr-taken dst.
    (for [k (iterator.range 0 ws-len)]
      (let
        [ws (& (array-ref word-sites k))]
        [wv : i64 (array-ref w-var (+ (* ws.p 2) ws.lane))]
        (when (>= wv 0) (set! (array-ref global-subst ws.dst) wv))))
    (IpaClonePlan place remat-main w-var global-subst)))

(define (ipa-clone-emit-block
  [bases : i64]
  [plan : (& IpaPackPlan)]
  [cplan : (& IpaClonePlan)]
  [params : (& ir.CompilerIrParamSeq)]
  [vmap : (& (__tl_dyn-array i64))]
  [var-to-p : (& (__tl_dyn-array i64))]
  [f : i64]
  [b : i64]
  [ctx-var : i64]
  [vars : i64]
  [lbl : i64]
  [instrs : (& instrs ir.CompilerIrInstrSeq)]
  [rw : (&mut ir.CompilerIrInstrRewrite)]
  [uses : (&mut uses ir.CompilerIrUseList)]
  [blk-mat : (&mut (__tl_dyn-array i64))]
  [nv : (&mut (__tl_dyn-array i64))]) : ir.CompilerIrBlock
  (let
    [np : i64 params.len]
    [mask : i64 (array-ref plan.fn-mask f)]
    [insert-pos : i64 0]
    [out : ir.CompilerIrInstrBuilder
      (ir.compiler-ir-instr-builder-with-capacity (+ instrs.len 8))]
    (for [p (iterator.range 0 np)]
      (set! (array-ref blk-mat p) -1))
    (while (< insert-pos instrs.len)
      (match (ir.compiler-ir-instr-seq-borrow instrs insert-pos)
        [(or (Phi _ _ _) (Alloc _ _) (AddrOf _ _ _)) (+= insert-pos 1)]
        [_ (break)]))
    ;; 1. Leading Phis and Alloc/AddrOf runs.
    (for [i (iterator.range 0 insert-pos)]
      (ir.compiler-ir-instr-builder-push!
        (&mut out)
        (ipa-rewrite-instr-vars
          rw
          (& cplan.global-subst)
          var-to-p
          (& blk-mat)
          vars
          false
          (ir.compiler-ir-instr-seq-ref instrs i))))
    ;; 2. Hoisted unpacks placed at block `b`.
    (for [p (iterator.range 0 np)]
      (when
        (ipa-mask-has? mask p)
        (let
          [s0 : i64 (ipa-plan-slot0 plan f p)]
          [s1 : i64 (ipa-plan-slot1 plan f p)]
          (if (and
            (= (ipa-param-kind-at bases params p) 2)
            (ipa-plan-word-only? plan f p))
            (begin
              (when
                (and
                  (>= s0 0)
                  (= (array-ref cplan.place (+ (* p 3) 1)) b)
                  (>= (array-ref cplan.w-var (* p 2)) 0))
                (ipa-emit-load-slot!
                  (&mut out)
                  nv
                  ctx-var
                  s0
                  (ast.AstType.U64)
                  (array-ref cplan.w-var (* p 2))))
              (when
                (and
                  (>= s1 0)
                  (= (array-ref cplan.place (+ (* p 3) 2)) b)
                  (>= (array-ref cplan.w-var (+ (* p 2) 1)) 0))
                (ipa-emit-load-slot!
                  (&mut out)
                  nv
                  ctx-var
                  s1
                  (ast.AstType.I64)
                  (array-ref cplan.w-var (+ (* p 2) 1)))))
            (when
              (= (array-ref cplan.place (* p 3)) b)
              (match (ir.compiler-ir-param-seq-borrow params p)
                [(Param _ pty old-pv)
                  (ipa-emit-unpack-param!
                    bases
                    (&mut out)
                    nv
                    ctx-var
                    s0
                    s1
                    pty
                    (array-ref vmap old-pv))]))))))
    ;; 3. Remaining instructions with substitution and local rematerialization.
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
                    (ipa-plan-word-only? plan f p)
                    (or (= lane 0) (= lane 1)))
                  (let
                    [wv : i64 (array-ref cplan.w-var (+ (* p 2) lane))]
                    (if (>= wv 0)
                      (begin
                        (when
                          (or
                            (< dst 0)
                            (>= dst vars)
                            (< (array-ref cplan.global-subst dst) 0))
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
                          (ipa-emit-load-slot!
                            (&mut out)
                            nv
                            ctx-var
                            slot
                            (ast.ty-node-persist wty)
                            dst)
                          (set! handled? true))))))))]
          [_ unit])
        (unless
          handled?
          (set! uses.len 0)
          (ir.compiler-ir-instr-uses-into! instr uses)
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
                    (array-ref cplan.remat-main p)
                    (< (array-ref blk-mat p) 0))
                  (match (ir.compiler-ir-param-seq-borrow params p)
                    [(Param _ pty _)
                      (let
                        [lv : i64 (ipa-next-var! nv)]
                        (ipa-emit-unpack-param!
                          bases
                          (&mut out)
                          nv
                          ctx-var
                          (ipa-plan-slot0 plan f p)
                          (ipa-plan-slot1 plan f p)
                          pty
                          lv)
                        (set! (array-ref blk-mat p) lv))])))))
          (ir.compiler-ir-instr-builder-push!
            (&mut out)
            (ipa-rewrite-instr-vars
              rw
              (& cplan.global-subst)
              var-to-p
              (& blk-mat)
              vars
              true
              (ir.compiler-ir-instr-seq-ref instrs i)))
          (when
            (ipa-instr-is-call? instr)
            (for [p (iterator.range 0 np)]
              (set! (array-ref blk-mat p) -1))))))
    (ir.CompilerIrBlock.Block lbl (ir.compiler-ir-instr-builder-to-seq out))))

(define (ipa-build-packed-clone
  [pools : ast.AstNodePoolContext]
  [bases : i64]
  [functions : (& functions ir.CompilerIrFunctionSeq)]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [plan : (& IpaPackPlan)]
  [build-cfg-loops : (-> (& ir.CompilerIrBlockList) IpaCfgLoops)]
  [f : i64]) : ir.CompilerIrFunction
  (match (ir.compiler-ir-function-seq-borrow functions f)
    [(Function _ params ret orig-vars blocks _ cold?)
      (let
        [mask : i64 (array-ref plan.fn-mask f)]
        [scc-id : i64 (array-ref plan.fn-scc f)]
        [slot-count : i64 (array-ref plan.fn-slot-count f)]
        [arr-ty : ast.AstType
          (ast.ast-ty-array-with-pools pools (& (ast.AstType.U64)) slot-count)]
        [ctx-ty : ast.AstType (ast.ast-ty-ref-with-pools pools 0 (& arr-ty))]
        [new-np : i64 1]
        [_cnt : unit
          (for [p (iterator.range 0 params.len)]
            (unless (ipa-mask-has? mask p) (+= new-np 1)))]
        [vmap : (__tl_dyn-array i64) (__tl_make-array i64 (+ orig-vars 1))]
        [_iv : unit
          (for [i (iterator.range 0 (+ orig-vars 1))]
            (set! (array-ref vmap i) -1))]
        [vars : i64 (+ orig-vars new-np)]
        [nv : (__tl_dyn-array i64) (__tl_make-array i64 1)]
        [pb : ir.CompilerIrParamBuilder
          (ir.compiler-ir-param-builder-with-capacity new-np)]
        [_snv : unit (set! (array-ref nv 0) vars)]
        [_pctx : unit
          (ir.compiler-ir-param-builder-push!
            (&mut pb)
            (ir.CompilerIrParam.Param "$__ipa_ctx" ctx-ty 0))]
        [_pvar : unit
          (let
            [npv : i64 1]
            (for [p (iterator.range 0 params.len)]
              (unless
                (ipa-mask-has? mask p)
                (match (ir.compiler-ir-param-seq-borrow params p)
                  [(Param pname pty pvar)
                    (when
                      (and (>= pvar 0) (< pvar orig-vars))
                      (set! (array-ref vmap pvar) npv))
                    (ir.compiler-ir-param-builder-push!
                      (&mut pb)
                      (ir.CompilerIrParam.Param
                        (string.copy pname)
                        (ast.ty-node-persist pty)
                        npv))
                    (+= npv 1)]))))]
        [_frest : unit
          (for [v (iterator.range 0 orig-vars)]
            (when
              (< (array-ref vmap v) 0)
              (set! (array-ref vmap v) (+ v new-np))))]
        [new-params : ir.CompilerIrParamSeq
          (ir.compiler-ir-param-builder-to-seq pb)]
        [remapped : ir.CompilerIrBlockList
          (ipa-remap-blocks-vars (& vmap) orig-vars blocks)]
        [step1 : ir.CompilerIrBlockList
          (if (>= scc-id 0)
            (ipa-rewrite-intra-scc-blocks
              fn-id-to-idx
              plan
              scc-id
              0
              (& remapped))
            remapped)]
        [cfg0 : IpaCfgLoops (build-cfg-loops (& step1))]
        [need-entry? : bool (ipa-cfg-entry-has-preds? (& cfg0))]
        [body : ir.CompilerIrBlockList
          (if need-entry?
            (ipa-prepend-no-pred-entry (& cfg0) step1)
            step1)]
        [cfg : IpaCfgLoops
          (if need-entry?
            (build-cfg-loops (& body))
            cfg0)]
        [var-to-p : (__tl_dyn-array i64) (__tl_make-array i64 (+ vars 1))]
        (for [i (iterator.range 0 (+ vars 1))]
          (set! (array-ref var-to-p i) -1))
        (for [p (iterator.range 0 params.len)]
          (when
            (ipa-mask-has? mask p)
            (let
              [ov : i64 (ipa-pack-param-var params p)]
              (when
                (and (>= ov 0) (< ov orig-vars))
                (let
                  [pv : i64 (array-ref vmap ov)]
                  (when
                    (and (>= pv 0) (< pv vars))
                    (set! (array-ref var-to-p pv) p)))))))
        (let
          [cplan : IpaClonePlan
            (ipa-clone-analyze-unpack
              plan
              (& cfg)
              (& body)
              (& new-params)
              (& var-to-p)
              f
              params.len
              vars
              (&mut nv))]
          (match (& body)
            [(Array seq)
              (let
                [out-blocks : ir.CompilerIrBlockBuilder
                  (ir.compiler-ir-block-builder-with-capacity seq.len)]
                [rw : ir.CompilerIrInstrRewrite
                  (ir.compiler-ir-instr-rewrite-new)]
                [uses : ir.CompilerIrUseList (ir.compiler-ir-use-list-new)]
                [blk-mat : (__tl_dyn-array i64)
                  (__tl_make-array i64 params.len)]
                (for [b (iterator.range 0 seq.len)]
                  (match (ir.compiler-ir-block-seq-borrow seq b)
                    [(Block lbl instrs)
                      (ir.compiler-ir-block-builder-push!
                        (&mut out-blocks)
                        (ipa-clone-emit-block
                          bases
                          plan
                          (& cplan)
                          params
                          (& vmap)
                          (& var-to-p)
                          f
                          b
                          0
                          vars
                          lbl
                          instrs
                          (&mut rw)
                          (&mut uses)
                          (&mut blk-mat)
                          (&mut nv)))]))
                (ir.CompilerIrFunction.Function
                  (array-ref plan.fn-clone-sym f)
                  new-params
                  (ast.ty-node-persist ret)
                  (array-ref nv 0)
                  (ir.compiler-ir-block-builder-to-list out-blocks)
                  (ir.CompilerIrFunctionAbi.Ordinary)
                  cold?))])))]))

;; Emit packing `StorePtr` instructions for one packed call site / wrapper.
(define (ipa-emit-pack-stores!
  [bases : i64]
  [out : (&mut ir.CompilerIrInstrBuilder)]
  [nv : (&mut (__tl_dyn-array i64))]
  [ctx-addr : i64]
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
                [kind : i64 (ipa-pack-param-kind bases pty)]
                (cond
                  [(and (= kind 1) (>= s0 0))
                    (let
                      [val : ir.CompilerIrValue
                        (match arg
                          [(Var v) (ir.CompilerIrValue.Var v)]
                          [_
                            (let
                              [tmp : i64 (ipa-next-var! nv)]
                              (ir.compiler-ir-instr-builder-push!
                                out
                                (ir.CompilerIrInstr.Mov
                                  tmp
                                  (ir.compiler-ir-clone-value arg)
                                  (ast.ty-node-persist pty)))
                              (ir.CompilerIrValue.Var tmp))])]
                      (ipa-emit-store-slot!
                        out
                        nv
                        ctx-addr
                        s0
                        val
                        (ast.ty-node-persist pty)))]
                  [(= kind 2)
                    (ipa-emit-fat-word-store! out nv ctx-addr s0 arg 0)
                    (ipa-emit-fat-word-store! out nv ctx-addr s1 arg 1)]
                  [else unit]))]))))))

(define (ipa-build-scc-wrapper
  [pools : ast.AstNodePoolContext]
  [bases : i64]
  [functions : (& ir.CompilerIrFunctionSeq)]
  [plan : (& IpaPackPlan)]
  [f : i64]) : ir.CompilerIrFunction
  (match (ir.compiler-ir-function-seq-borrow functions f)
    [(Function fname params ret _ _ _ cold?)
      (let
        [mask : i64 (array-ref plan.fn-mask f)]
        [sc : i64 (array-ref plan.fn-slot-count f)]
        [max-pv : i64 -1]
        (for [p (iterator.range 0 params.len)]
          (let
            [pv : i64 (ipa-pack-param-var params p)]
            (when (> pv max-pv) (set! max-pv pv))))
        (let
          [nv : (__tl_dyn-array i64) (__tl_make-array i64 1)]
          [out : ir.CompilerIrInstrBuilder
            (ir.compiler-ir-instr-builder-with-capacity (+ (* sc 5) 8))]
          [pvals : ir.CompilerIrValueBuilder
            (ir.compiler-ir-value-builder-with-capacity params.len)]
          [v0 : i64 (+ max-pv 1)]
          [ctx-addr : i64 (+ v0 sc)]
          (set! (array-ref nv 0) (+ ctx-addr 1))
          (for [p (iterator.range 0 params.len)]
            (ir.compiler-ir-value-builder-push!
              (&mut pvals)
              (ir.CompilerIrValue.Var (ipa-pack-param-var params p))))
          (ipa-emit-ctx-alloc! pools (&mut out) v0 ctx-addr sc)
          (let
            [pseq : ir.CompilerIrValueSeq
              (ir.compiler-ir-value-builder-to-seq pvals)]
            [pargs : ir.CompilerIrCallArgs
              (ir.compiler-ir-call-args-from-seq (& pseq))]
            [call-dst : i64 (ipa-next-var! (&mut nv))]
            (ipa-emit-pack-stores!
              bases
              (&mut out)
              (&mut nv)
              ctx-addr
              plan
              f
              params
              (& pargs))
            (ir.compiler-ir-instr-builder-push!
              (&mut out)
              (ir.CompilerIrInstr.Call
                call-dst
                (array-ref plan.fn-clone-sym f)
                (ipa-pack-call-args ctx-addr mask (& pargs))
                (ast.ty-node-persist ret)))
            (match ret
              [(ast.AstType.Never) unit]
              [(ast.AstType.Unit)
                (ir.compiler-ir-instr-builder-push!
                  (&mut out)
                  (ir.CompilerIrInstr.Return (ir.CompilerIrMaybeValue.No)))]
              [_
                (ir.compiler-ir-instr-builder-push!
                  (&mut out)
                  (ir.CompilerIrInstr.Return
                    (ir.CompilerIrMaybeValue.Some
                      (ir.CompilerIrValue.Var call-dst))))]))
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
              (ir.compiler-ir-clone-param-seq pools params)
              (ast.ty-node-persist ret)
              (array-ref nv 0)
              (ir.compiler-ir-block-builder-to-list bb)
              (ir.CompilerIrFunctionAbi.Ordinary)
              cold?))))]))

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
              (and
                (ipa-mask-has? mask p)
                (not
                  (ipa-pack-value-eq?
                    (ipa-pack-call-arg-borrow rep-args p)
                    (ipa-pack-call-arg-borrow args p))))
              (return false)))
          true]
        [_ false])]))

(define (ipa-caller-emit-block
  [pools : ast.AstNodePoolContext]
  [bases : i64]
  [functions : (& functions ir.CompilerIrFunctionSeq)]
  [plan : (& IpaPackPlan)]
  [seq : (& seq ir.CompilerIrBlockSeq)]
  [groups : (& groups (__tl_dyn-array IpaCallerPackGroup))]
  [group-count : i64]
  [group-next : (& (__tl_dyn-array i64))]
  [blk-group-head : (& (__tl_dyn-array i64))]
  [redirs : (& redirs (__tl_dyn-array IpaCallerRedirect))]
  [redir-count : i64]
  [b : i64]
  [rcur : (&mut (__tl_dyn-array i64))]
  [nv : (&mut (__tl_dyn-array i64))]) : ir.CompilerIrBlock
  (match (ir.compiler-ir-block-seq-borrow seq b)
    [(Block lbl instrs)
      (let
        [out : ir.CompilerIrInstrBuilder
          (ir.compiler-ir-instr-builder-with-capacity (+ instrs.len 8))]
        [has-term? : bool
          (and
            (> instrs.len 0)
            (ir.compiler-ir-instr-terminator?
              (ir.compiler-ir-instr-seq-borrow instrs (- instrs.len 1))))]
        [body-end : i64
          (if has-term?
            (- instrs.len 1)
            instrs.len)]
        (when
          (= b 0)
          (for [g (iterator.range 0 group-count)]
            (let
              [grp (& (array-ref groups g))]
              (ipa-emit-ctx-alloc!
                pools
                (&mut out)
                grp.v0-alloc-var
                grp.ctx-addr-var
                grp.slot-count))))
        (for [i (iterator.range 0 body-end)]
          (let
            [rc : i64 (array-ref rcur 0)]
            (if (and
              (< rc redir-count)
              (= (array-ref redirs rc).block b)
              (= (array-ref redirs rc).instr i))
              (let
                [rd (& (array-ref redirs rc))]
                [grp (& (array-ref groups rd.group-idx))]
                [f : i64 rd.callee]
                (set! (array-ref rcur 0) (+ rc 1))
                (match (ir.compiler-ir-instr-seq-borrow instrs i)
                  [(Call dst _ args call-ty)
                    (ir.compiler-ir-instr-builder-push!
                      (&mut out)
                      (ir.CompilerIrInstr.Call
                        dst
                        (array-ref plan.fn-clone-sym f)
                        (ipa-pack-call-args
                          grp.ctx-addr-var
                          (array-ref plan.fn-mask f)
                          args)
                        (ast.ty-node-persist call-ty)))]
                  [_
                    (ir.compiler-ir-instr-builder-push!
                      (&mut out)
                      (ir.compiler-ir-instr-seq-ref instrs i))]))
              (ir.compiler-ir-instr-builder-push!
                (&mut out)
                (ir.compiler-ir-instr-seq-ref instrs i)))))
        (let
          [g : i64 (array-ref blk-group-head b)]
          (while (>= g 0)
            (let
              [grp (& (array-ref groups g))]
              (match (ir.compiler-ir-function-seq-borrow functions grp.callee)
                [(Function _ f-params _ _ _ _ _)
                  (match (ir.compiler-ir-block-seq-borrow seq grp.rep-block)
                    [(Block _ rep-instrs)
                      (match (ir.compiler-ir-instr-seq-borrow
                        rep-instrs
                        grp.rep-instr)
                        [(Call _ _ rep-args _)
                          (ipa-emit-pack-stores!
                            bases
                            (&mut out)
                            nv
                            grp.ctx-addr-var
                            plan
                            grp.callee
                            f-params
                            rep-args)]
                        [_ unit])])]))
            (set! g (array-ref group-next g))))
        (when
          has-term?
          (ir.compiler-ir-instr-builder-push!
            (&mut out)
            (ir.compiler-ir-instr-seq-ref instrs (- instrs.len 1))))
        (ir.CompilerIrBlock.Block lbl (ir.compiler-ir-instr-builder-to-seq out)))]))

(define (ipa-rewrite-caller-with-cfg
  [pools : ast.AstNodePoolContext]
  [bases : i64]
  [functions : (& functions ir.CompilerIrFunctionSeq)]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [plan : (& IpaPackPlan)]
  [cfg : (& IpaCfgLoops)]
  [def-blk : (& (__tl_dyn-array i64))]
  [caller-fn : ir.CompilerIrFunction]
  [c : i64]) : ir.CompilerIrFunction
  (when
    (or (= cfg.loop-count 0) (ipa-cfg-entry-has-preds? cfg))
    (return caller-fn))
  (match (& caller-fn)
    [(Function cname cparams cret cvars cblocks cabi ccold?)
      (when (ipa-entry-starts-with-phi? cblocks) (return caller-fn))
      (let
        [nv : (__tl_dyn-array i64) (__tl_make-array i64 1)]
        [groups : (__tl_dyn-array IpaCallerPackGroup)
          (__tl_make-array IpaCallerPackGroup 8)]
        [group-count : i64 0]
        [group-next : (__tl_dyn-array i64) (__tl_make-array i64 8)]
        [group-next-len : i64 0]
        [blk-group-head : (__tl_dyn-array i64) (__tl_make-array i64 cfg.bcount)]
        [redirs : (__tl_dyn-array IpaCallerRedirect)
          (__tl_make-array IpaCallerRedirect 8)]
        [redir-count : i64 0]
        (set! (array-ref nv 0) cvars)
        (for [b (iterator.range 0 cfg.bcount)]
          (set! (array-ref blk-group-head b) -1))
        (match cblocks
          [(Array seq)
            (for [b (iterator.range 0 seq.len)]
              (let
                [lin : i64 (array-ref cfg.innermost b)]
                (when
                  (>= lin 0)
                  (match (ir.compiler-ir-block-seq-borrow seq b)
                    [(Block _ instrs)
                      (for [i (iterator.range 0 instrs.len)]
                        (match (ir.compiler-ir-instr-seq-borrow instrs i)
                          [(Call _ cal-sym args call-ty)
                            (when
                              (and
                                (not (ipa-never-type? call-ty))
                                (ipa-pack-call-args-non-sret? args))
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
                                      (not (array-ref cfg.has-child lin))
                                      (>=
                                        (array-ref plan.fn-slot-count f)
                                        ipa-pack-outer-loop-min-words)))
                                  (match (ir.compiler-ir-function-seq-borrow
                                    functions
                                    f)
                                    [(Function _ f-params _ _ _ _ _)
                                      (when
                                        (=
                                          (ir.compiler-ir-call-args-count args)
                                          f-params.len)
                                        (let
                                          [mask : i64
                                            (array-ref plan.fn-mask f)]
                                          [sb : i64
                                            (ipa-choose-caller-store-block
                                              bases
                                              cfg
                                              def-blk
                                              cvars
                                              b
                                              args
                                              f-params
                                              mask)]
                                          (when
                                            (>= sb 0)
                                            (let
                                              [gidx : i64 -1]
                                              [g : i64
                                                (array-ref blk-group-head sb)]
                                              (while (>= g 0)
                                                (when
                                                  (ipa-group-matches?
                                                    seq
                                                    (& (array-ref groups g))
                                                    f
                                                    sb
                                                    mask
                                                    args
                                                    f-params.len)
                                                  (set! gidx g)
                                                  (break))
                                                (set!
                                                  g
                                                  (array-ref group-next g)))
                                              (when
                                                (< gidx 0)
                                                (let
                                                  [sc : i64
                                                    (array-ref
                                                      plan.fn-slot-count
                                                      f)]
                                                  [v0 : i64 (array-ref nv 0)]
                                                  [ca : i64 (+ v0 sc)]
                                                  [prev : i64
                                                    (array-ref
                                                      blk-group-head
                                                      sb)]
                                                  (set!
                                                    (array-ref nv 0)
                                                    (+ ca 1))
                                                  (set! gidx group-count)
                                                  (ipa-arr-push!
                                                    IpaCallerPackGroup
                                                    groups
                                                    group-count
                                                    (IpaCallerPackGroup
                                                      f
                                                      sb
                                                      ca
                                                      v0
                                                      sc
                                                      b
                                                      i))
                                                  (ipa-arr-push!
                                                    i64
                                                    group-next
                                                    group-next-len
                                                    prev)
                                                  (set!
                                                    (array-ref
                                                      blk-group-head
                                                      sb)
                                                    gidx)))
                                              (ipa-arr-push!
                                                IpaCallerRedirect
                                                redirs
                                                redir-count
                                                (IpaCallerRedirect b i f gidx))))))]))))]
                          [_ unit]))]))))])
        (when (= redir-count 0) (return caller-fn))
        (match cblocks
          [(Array seq)
            (let
              [out-blocks : ir.CompilerIrBlockBuilder
                (ir.compiler-ir-block-builder-with-capacity seq.len)]
              [rcur : (__tl_dyn-array i64) (__tl_make-array i64 1)]
              (for [b (iterator.range 0 seq.len)]
                (ir.compiler-ir-block-builder-push!
                  (&mut out-blocks)
                  (ipa-caller-emit-block
                    pools
                    bases
                    functions
                    plan
                    seq
                    (& groups)
                    group-count
                    (& group-next)
                    (& blk-group-head)
                    (& redirs)
                    redir-count
                    b
                    (&mut rcur)
                    (&mut nv))))
              (ir.CompilerIrFunction.Function
                cname
                (ir.compiler-ir-clone-param-seq pools cparams)
                (ast.ty-node-persist cret)
                (array-ref nv 0)
                (ir.compiler-ir-block-builder-to-list out-blocks)
                (ir.compiler-ir-clone-function-abi pools cabi)
                ccold?))]))]))

(define (ipa-rewrite-caller-fresh
  [pools : ast.AstNodePoolContext]
  [bases : i64]
  [functions : (& functions ir.CompilerIrFunctionSeq)]
  [fn-id-to-idx : (& ipa_i64_map.Map)]
  [plan : (& IpaPackPlan)]
  [build-cfg-loops : (-> (& ir.CompilerIrBlockList) IpaCfgLoops)]
  [caller-fn : ir.CompilerIrFunction]
  [c : i64]) : ir.CompilerIrFunction
  (let
    [cand? : bool
      (match (& caller-fn)
        [(Function _ _ _ _ cblocks _ _)
          (and
            (=
              (ipa-caller-has-tailcall-or-candidate?
                cblocks
                fn-id-to-idx
                (& plan.fn-elig-idx)
                c)
              1)
            (not (ipa-entry-starts-with-phi? cblocks)))])]
    (unless cand? (return caller-fn))
    (let
      [cfg : IpaCfgLoops
        (match (& caller-fn)
          [(Function _ _ _ _ cblocks _ _) (build-cfg-loops cblocks)])]
      (when
        (or (= cfg.loop-count 0) (ipa-cfg-entry-has-preds? (& cfg)))
        (return caller-fn))
      (let
        [def-blk : (__tl_dyn-array i64)
          (match (& caller-fn)
            [(Function _ cp _ cv cb _ _) (ipa-build-def-blocks cp cv cb)])]
        (ipa-rewrite-caller-with-cfg
          pools
          bases
          functions
          fn-id-to-idx
          plan
          (& cfg)
          (& def-blk)
          caller-fn
          c)))))

;; ---------------------------------------------------------------------------
;; Top-level entry point
;; ---------------------------------------------------------------------------
(define (opt-ipa-arg-pack-program
  [pools : ast.AstNodePoolContext]
  [bases : i64]
  [globals : (& ir.CompilerIrGlobalSeq)]
  [externs : (& ir.CompilerIrExternSeq)]
  [functions : ir.CompilerIrFunctionSeq]
  [library-mode? : bool]
  [trace? : bool]
  [build-cfg-loops : (-> (& ir.CompilerIrBlockList) IpaCfgLoops)]) : ir.CompilerIrFunctionSeq
  (when (or library-mode? (<= functions.len 0)) (return functions))
  (let
    [n : i64 functions.len]
    [exported : ipa_i64_map.Map (ipa_i64_map.with-capacity 16)]
    [used-syms : ipa_i64_map.Map
      (ipa_i64_map.with-capacity (+ (* (+ externs.len globals.len) 2) 16))]
    [fn-id-to-idx : ipa_i64_map.Map (ipa_i64_map.with-capacity (+ (* n 2) 1))]
    [fn-elig-idx : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    [elig-fn : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    [packable-mask : (__tl_dyn-array i64) (__tl_make-array i64 n)]
    [ecount : i64 0]
    (for [i (iterator.range 0 n)]
      (set! (array-ref fn-elig-idx i) -1))
    (for [i (iterator.range 0 externs.len)]
      (match (ir.compiler-ir-extern-seq-borrow externs i)
        [(Extern name-id _ _ _ _ sym-id _ provided _ _ _ _)
          (let
            [nid : i64 (ir.compiler-ir-symbol-id name-id)]
            (ipa_i64_map.insert-ref! (&mut used-syms) nid 1)
            (when
              (>= sym-id 0)
              (ipa_i64_map.insert-ref!
                (&mut used-syms)
                (ir.compiler-ir-symbol-id sym-id)
                1))
            (when provided (ipa_i64_map.insert-ref! (&mut exported) nid 1)))]))
    (for [i (iterator.range 0 globals.len)]
      (match (ir.compiler-ir-global-seq-borrow globals i)
        [(Global gname _ init-val _)
          (ipa_i64_map.insert-ref!
            (&mut used-syms)
            (ir.compiler-ir-symbol-id gname)
            1)
          (match init-val
            [(RuntimeGlobal init-sym)
              (ipa_i64_map.insert-ref!
                (&mut exported)
                (ir.compiler-ir-symbol-id init-sym)
                1)]
            [_ unit])]))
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
                  (ipa-pack-function-gp-words bases params)
                  ipa-pack-min-gp-words))
              (let
                [pmask : i64
                  (ipa-pack-compute-packable-mask bases params vars blocks)]
                (when
                  (ipa-pack-mask-ok? bases params pmask)
                  (set! (array-ref fn-elig-idx i) ecount)
                  (set! (array-ref elig-fn ecount) i)
                  (set! (array-ref packable-mask i) pmask)
                  (+= ecount 1)))))]))
    (when (= ecount 0) (return functions))
    ;; 2. Initialize plan table (param arrays sized by eligible-count).
    (let
      [ptlen : i64 (* ecount ipa-pack-max-params)]
      [plan : IpaPackPlan
        (IpaPackPlan
          fn-elig-idx
          (__tl_make-array i64 n)
          (__tl_make-array i64 n)
          (__tl_make-array i64 n)
          (__tl_make-array i64 n)
          (__tl_make-array i64 n)
          (__tl_make-array i64 ptlen)
          (__tl_make-array i64 ptlen)
          (__tl_make-array bool ptlen)
          0)]
      (for [i (iterator.range 0 n)]
        (set! (array-ref plan.fn-scc i) -1)
        (set! (array-ref plan.fn-clone-sym i) -1))
      (for [i (iterator.range 0 ptlen)]
        (set! (array-ref plan.param-slot0 i) -1)
        (set! (array-ref plan.param-slot1 i) -1))
      ;; 3. Phase 1: Tarjan SCC over eligible functions with O(ecount) bucketing.
      (let
        [scc : IpaSccGraph
          (ipa-scc-build
            (& functions)
            (& fn-id-to-idx)
            (& plan.fn-elig-idx)
            (& elig-fn)
            ecount)]
        [scc-off : (__tl_dyn-array i64)
          (__tl_make-array i64 (+ scc.scc-count 1))]
        [scc-cur : (__tl_dyn-array i64) (__tl_make-array i64 scc.scc-count)]
        [scc-members : (__tl_dyn-array i64) (__tl_make-array i64 ecount)]
        [acc : i64 0]
        (for [sid (iterator.range 0 scc.scc-count)]
          (set! (array-ref scc-off sid) acc)
          (set! (array-ref scc-cur sid) acc)
          (+= acc (array-ref scc.scc-size sid)))
        (set! (array-ref scc-off scc.scc-count) acc)
        (for [e (iterator.range 0 ecount)]
          (let
            [sid : i64 (array-ref scc.scc-of e)]
            [at : i64 (array-ref scc-cur sid)]
            (set! (array-ref scc-members at) (array-ref elig-fn e))
            (set! (array-ref scc-cur sid) (+ at 1))))
        (for [sid (iterator.range 0 scc.scc-count)]
          (let
            [sz : i64 (array-ref scc.scc-size sid)]
            [mstart : i64 (array-ref scc-off sid)]
            (cond
              [(= sz 1)
                (let
                  [f : i64 (array-ref scc-members mstart)]
                  (when
                    (array-ref scc.has-self-edge (array-ref plan.fn-elig-idx f))
                    (ipa-analyze-self-scc!
                      bases
                      (& functions)
                      (& packable-mask)
                      f
                      sid
                      (& fn-id-to-idx)
                      (& scc.scc-of)
                      build-cfg-loops
                      (&mut plan))))]
              [(>= sz 2)
                (ipa-analyze-mutual-scc!
                  bases
                  (& functions)
                  (& packable-mask)
                  sid
                  (& scc-members)
                  mstart
                  sz
                  (& fn-id-to-idx)
                  (& scc.scc-of)
                  (&mut plan))]
              [else unit]))))
      ;; 4. Phase 2: Loop-invariant call-site analysis + caller CFG/def cache.
      (let
        [caller-cache : IpaCallerCache
          (ipa-analyze-loop-sites!
            bases
            (& functions)
            (& fn-id-to-idx)
            (& packable-mask)
            build-cfg-loops
            (&mut plan))]
        (when (= plan.packed-count 0) (return functions))
        ;; 5. Mint clone symbols deterministically (checking fns, externs, globals, clones).
        (for [f (iterator.range 0 n)]
          (when
            (!= (array-ref plan.fn-kind f) ipa-pack-kind-none)
            (match (ir.compiler-ir-function-seq-borrow (& functions) f)
              [(Function fname _ _ _ _ _ _)
                (set!
                  (array-ref plan.fn-clone-sym f)
                  (ipa-mint-clone-symbol
                    (& fn-id-to-idx)
                    (&mut used-syms)
                    fname))])))
        ;; 6. Rewrite non-SCC callers via cache, then emit wrappers & clones.
        (let
          [step1-b : ir.CompilerIrFunctionBuilder
            (ir.compiler-ir-function-builder-with-capacity n)]
          (for [i (iterator.range 0 n)]
            (let
              [ci : i64 (array-ref caller-cache.slot i)]
              (ir.compiler-ir-function-builder-push!
                (&mut step1-b)
                (if (or
                  (= (array-ref plan.fn-kind i) ipa-pack-kind-scc)
                  (< ci 0))
                  (ir.compiler-ir-function-seq-ref (& functions) i)
                  (ipa-rewrite-caller-with-cfg
                    pools
                    bases
                    (& functions)
                    (& fn-id-to-idx)
                    (& plan)
                    (& (array-ref caller-cache.cfg ci))
                    (& (array-ref caller-cache.def-blk ci))
                    (ir.compiler-ir-function-seq-ref (& functions) i)
                    i)))))
          (let
            [step1-fns : ir.CompilerIrFunctionSeq
              (ir.compiler-ir-function-builder-to-seq step1-b)]
            [out : ir.CompilerIrFunctionBuilder
              (ir.compiler-ir-function-builder-with-capacity
                (+ n plan.packed-count))]
            (for [i (iterator.range 0 n)]
              (ir.compiler-ir-function-builder-push!
                (&mut out)
                (if (= (array-ref plan.fn-kind i) ipa-pack-kind-scc)
                  (ipa-build-scc-wrapper pools bases (& functions) (& plan) i)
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
                (ir.compiler-ir-function-builder-push!
                  (&mut out)
                  (if (= (array-ref plan.fn-kind f) ipa-pack-kind-scc)
                    (ipa-rewrite-caller-fresh
                      pools
                      bases
                      (& functions)
                      (& fn-id-to-idx)
                      (& plan)
                      build-cfg-loops
                      (ipa-build-packed-clone
                        pools
                        bases
                        (& functions)
                        (& fn-id-to-idx)
                        (& plan)
                        build-cfg-loops
                        f)
                      f)
                    (ipa-build-packed-clone
                      pools
                      bases
                      (& step1-fns)
                      (& fn-id-to-idx)
                      (& plan)
                      build-cfg-loops
                      f)))))
            (ir.compiler-ir-function-builder-to-seq out)))))))