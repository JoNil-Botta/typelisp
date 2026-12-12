;; compiler_x64_mir_shrink.tl - Closed-image size passes over the committed
;; typed MIR functions of a data sink. They are encoded after the legacy text
;; closed-image passes ran, so they plan their own:
;; - identical code folding: functions whose MirInstr streams, blocks, SEH
;;   shape and abort rows match (up to their own symbol and function-local
;;   label numbering) keep the first body, and the other symbol becomes an
;;   alias of it (`fn-fold`), unless the image can observe its address;
;; - outlining (`-O2`): repeated straight-line runs of cold functions, and
;;   repeated block copies of all, call one helper, selected by the legacy text
;;   outliner's miner over MIR tokens;
;; - cross-function identical tails (`fn-tail`, ELF): a block suffix ending in
;;   `ret` or a tail `jmp` jumps into an earlier copy.
;; compiler_x64_mir_object applies the fold and tail plans while encoding.
(import compiler_backend_runtime_prune as runtime_prune)
(import compiler_outline_miner as miner)
(import compiler_x64_mir_object as mir_obj)
(import stdlib.hashmap)
(import stdlib.iterator)
(import stdlib.string)
(import stdlib.vector)
(import (hashmap.hashmap i64 i64) as shrink_map)
(import (vector.vector i64 core) as mir_i64s)
(import (vector.vector String core) as mir_strings)
(import (vector.vector mir_obj.MirInstr core) as mir_instrs)
(import (vector.vector mir_obj.MirAbortRow core) as mir_rows)
(import (vector.vector mir_obj.MirFunctionUnit core) as mir_fn_units)
(import (vector.vector mir_obj.MirDataItem core) as data_items)

;; The sink vectors one pass reads.
(defstruct MirShrinkView
  (instrs mir_instrs.Vec)
  (blocks mir_i64s.Vec)
  (syms mir_strings.Vec)
  (rows mir_rows.Vec))

(define (shrink-view [ptr : (MutPtr mir_obj.MirDataSinkData)]) : MirShrinkView
  (unsafe
    (MirShrinkView
      (deref ptr).fn-instrs
      (deref ptr).fn-block-starts
      (deref ptr).fn-syms
      (deref ptr).fn-rows)))

(define (sym-hash [name : (& str)]) : i64
  (runtime_prune.fold-symbol-hash name))

(define (mix [h : i64] [v : i64]) : i64
  (+ (* h 1099511628211) v))

(define (local-op? [op : i64]) : bool
  (or
    (= op mir_obj.mir-op-jcc-local)
    (= op mir_obj.mir-op-jmp-local)
    (= op mir_obj.mir-op-local)))

;; Function-local labels number from a sink-wide counter: identical bodies
;; differ by the lowest id they use.
(define (local-base
  [instrs : (& mir_instrs.Vec)]
  [fu : (& mir_obj.MirFunctionUnit)]) : i64
  (let
    [base : i64 0]
    [seen? : bool false]
    (for [k (iterator.range fu.instr-start (+ fu.instr-start fu.instr-len))]
      (let
        [ins : mir_obj.MirInstr (array-ref instrs.slots k)]
        (when
          (and
            (local-op? (cast ins.op : i64))
            (or (not seen?) (< ins.imm base)))
          (set! base ins.imm)
          (set! seen? true))))
    base))

;; The symbol-free part of an instruction's immediate; a symbol operand hashes
;; its name, and the function's own name is 0.
(define (instr-imm
  [syms : (& mir_strings.Vec)]
  [fu : (& mir_obj.MirFunctionUnit)]
  [lbase : i64]
  [ins : mir_obj.MirInstr]) : i64
  (let
    [op : i64 (cast ins.op : i64)]
    (cond
      [(>= (mir_obj.mir-instr-sym ins) 0)
        (let
          [name (& (array-ref syms.slots (mir_obj.mir-instr-sym ins)))]
          (if (string.eq name (& fu.symbol))
            0
            (mix (sym-hash name) (mir_obj.mir-instr-rest ins))))]
      [(local-op? op) (- ins.imm lbase)]
      [else ins.imm])))

(define (instr-key [ins : mir_obj.MirInstr]) : i64
  (+
    (shl (cast ins.op : i64) 56)
    (+
      (shl (cast ins.width : i64) 48)
      (+
        (shl (cast ins.cc : i64) 40)
        (+
          (shl (cast ins.dst : i64) 32)
          (+
            (shl (cast ins.src1 : i64) 24)
            (+
              (shl (cast ins.src2 : i64) 16)
              (+ (shl (cast ins.scale : i64) 8) (cast ins.flags : i64)))))))))

(define (unit-shape [fu : (& mir_obj.MirFunctionUnit)]) : i64
  (mix
    (mix
      (mix (mix (mix fu.align fu.instr-len) fu.block-count) fu.seh-push-count)
      fu.seh-stack-alloc)
    (mix fu.seh-prolog-end fu.row-count)))

(define (unit-hash
  [view : (& MirShrinkView)]
  [fu : (& mir_obj.MirFunctionUnit)]) : i64
  (let
    [h : i64 (unit-shape fu)]
    [lbase : i64 (local-base (& view.instrs) fu)]
    (for [b (iterator.range 0 fu.block-count)]
      (set!
        h
        (mix
          h
          (- (array-ref view.blocks.slots (+ fu.block-start b)) fu.instr-start))))
    (for [k (iterator.range fu.instr-start (+ fu.instr-start fu.instr-len))]
      (let
        [ins : mir_obj.MirInstr (array-ref view.instrs.slots k)]
        (set!
          h
          (mix (mix h (instr-key ins)) (instr-imm (& view.syms) fu lbase ins)))))
    (for [r (iterator.range fu.row-start (+ fu.row-start fu.row-count))]
      (let
        [row (& (array-ref view.rows.slots r))]
        (set! h (mix (mix (mix h row.kind) row.loc) (sym-hash (& row.path))))))
    h))

(define (same-imm?
  [view : (& MirShrinkView)]
  [a : (& mir_obj.MirFunctionUnit)]
  [abase : i64]
  [x : mir_obj.MirInstr]
  [b : (& mir_obj.MirFunctionUnit)]
  [bbase : i64]
  [y : mir_obj.MirInstr]) : bool
  (let
    [op : i64 (cast x.op : i64)]
    (cond
      [(>= (mir_obj.mir-instr-sym x) 0)
        (let
          [xn (& (array-ref view.syms.slots (mir_obj.mir-instr-sym x)))]
          [yn (& (array-ref view.syms.slots (mir_obj.mir-instr-sym y)))]
          [xself : bool (string.eq xn (& a.symbol))]
          [yself : bool (string.eq yn (& b.symbol))]
          (and
            (= (mir_obj.mir-instr-rest x) (mir_obj.mir-instr-rest y))
            (= xself yself)
            (or xself (string.eq xn yn))))]
      [(local-op? op) (= (- x.imm abase) (- y.imm bbase))]
      [else (= x.imm y.imm)])))

(define (same-row? [x : (& mir_obj.MirAbortRow)] [y : (& mir_obj.MirAbortRow)]) : bool
  (and
    (= x.kind y.kind)
    (= x.loc y.loc)
    (string.eq (& x.path) (& y.path))
    (string.eq (& x.text) (& y.text))))

(define (same-unit?
  [view : (& MirShrinkView)]
  [a : (& mir_obj.MirFunctionUnit)]
  [b : (& mir_obj.MirFunctionUnit)]) : bool
  (when (!= (unit-shape a) (unit-shape b)) (return false))
  (for [i (iterator.range 0 a.block-count)]
    (when
      (!=
        (- (array-ref view.blocks.slots (+ a.block-start i)) a.instr-start)
        (- (array-ref view.blocks.slots (+ b.block-start i)) b.instr-start))
      (return false)))
  (let
    [abase : i64 (local-base (& view.instrs) a)]
    [bbase : i64 (local-base (& view.instrs) b)]
    (for [i (iterator.range 0 a.instr-len)]
      (let
        [x : mir_obj.MirInstr (array-ref view.instrs.slots (+ a.instr-start i))]
        [y : mir_obj.MirInstr (array-ref view.instrs.slots (+ b.instr-start i))]
        (when
          (or
            (!= (instr-key x) (instr-key y))
            (not (same-imm? view a abase x b bbase y)))
          (return false)))))
  (all? [i (iterator.range 0 a.row-count)]
    (same-row?
      (& (array-ref view.rows.slots (+ a.row-start i)))
      (& (array-ref view.rows.slots (+ b.row-start i))))))

;; Names whose address a MIR function operand or static data item can observe,
;; plus the exported names a foreign caller may compare.
(define (taken-hashes
  [view : (& MirShrinkView)]
  [items : (& data_items.Vec)]
  [export-hashes : (& (__tl_dyn-array i64))]) : shrink_map.Map
  (let
    [taken : shrink_map.Map (shrink_map.with-capacity 1024)]
    (for [i (iterator.range 0 (array-length export-hashes))]
      (shrink_map.insert-ref! (&mut taken) (array-ref export-hashes i) 1))
    (for [k (iterator.range 0 view.instrs.len)]
      (let
        [ins : mir_obj.MirInstr (array-ref view.instrs.slots k)]
        [op : i64 (cast ins.op : i64)]
        (when
          (and
            (>= (mir_obj.mir-instr-sym ins) 0)
            (!= op mir_obj.mir-op-call-sym)
            (!= op mir_obj.mir-op-jmp-sym))
          (shrink_map.insert-ref!
            (&mut taken)
            (sym-hash
              (& (array-ref view.syms.slots (mir_obj.mir-instr-sym ins))))
            1))))
    (for [i (iterator.range 0 items.len)]
      (match (& (array-ref items.slots i))
        [(WordSymbol name _ _)
          (shrink_map.insert-ref! (&mut taken) (sym-hash name) 1)]
        [(Alias name base _)
          (shrink_map.insert-ref! (&mut taken) (sym-hash name) 1)
          (shrink_map.insert-ref! (&mut taken) (sym-hash base) 1)]
        [_ unit]))
    taken))

;; Named labels (switch cases) and function sections keep a body of its own.
(define (foldable?
  [view : (& MirShrinkView)]
  [fu : (& mir_obj.MirFunctionUnit)]) : bool
  (and
    (not fu.function-section)
    (> fu.instr-len 0)
    (not
      (any? [k (iterator.range fu.instr-start (+ fu.instr-start fu.instr-len))]
        (let
          [op : i64 (cast (array-ref view.instrs.slots k).op : i64)]
          (or (= op mir_obj.mir-op-label) (= op mir_obj.mir-op-blk-label)))))))

;; Plan the identical-function folds of the sink at `sink-address` (0: none)
;; into its `fn-fold`: per function, the index of the earlier identical
;; function whose body it shares, or -1. The closed-image caller owns the
;; policy (closed executable, no debug info), as for the legacy text fold.
(define (fold-identical-functions!
  [sink-address : i64]
  [export-hashes : (& (__tl_dyn-array i64))]) : unit
  (when (= sink-address 0) (return unit))
  (let
    [ptr
      (mir_obj.mir-data-sink-ptr
        (mir_obj.mir-data-sink-from-address sink-address))]
    [units : mir_fn_units.Vec
      (unsafe
        (deref ptr).fn-units)]
    [items : data_items.Vec
      (unsafe
        (deref ptr).items)]
    [view : MirShrinkView (shrink-view ptr)]
    [taken : shrink_map.Map (taken-hashes (& view) (& items) export-hashes)]
    [first : shrink_map.Map (shrink_map.with-capacity units.len)]
    [fold : mir_i64s.Vec
      (in-arena
        (mir_obj.mir-data-sink-home-arena ptr)
        (mir_i64s.with-capacity units.len))]
    [any? : bool false]
    (for [i (iterator.range 0 units.len)]
      (let
        [fu (& (array-ref units.slots i))]
        [into : i64 -1]
        (when
          (and
            (foldable? (& view) fu)
            (= (shrink_map.get-value-or (& taken) (sym-hash (& fu.symbol)) 0) 0))
          (let
            [h : i64 (unit-hash (& view) fu)]
            [k : i64 (shrink_map.get-value-or (& first) h -1)]
            (if (< k 0)
              (shrink_map.insert-ref! (&mut first) h i)
              (when
                (same-unit? (& view) (& (array-ref units.slots k)) fu)
                (set! into k)
                (set! any? true)))))
        (mir_i64s.push-ref! (&mut fold) into)))
    (unsafe
      (set!
        (deref ptr).fn-fold
        (if any?
          fold
          (mir_i64s.new))))))

(define tail-max-depth : i64
  64)

;; A shared tail saves at least one byte over its 5-byte jump.
(define tail-min-bytes : i64
  6)

;; Encoded bytes of an instruction a shared tail may hold: straight-line code
;; and direct calls without an abort row (its row is keyed by return pc).
;; `code` is the pass's one scratch encoding.
(define (tail-bytes [code : (&mut mir_obj.MirCode)] [ins : mir_obj.MirInstr]) : i64
  (let
    [op : i64 (cast ins.op : i64)]
    (cond
      [(or
          (= op mir_obj.mir-op-call-sym)
          (= op mir_obj.mir-op-jmp-sym)
          (= op mir_obj.mir-op-call-helper))
        (if (= (cast ins.flags : i64) 0)
          5
          -1)]
      [(or
          (= op mir_obj.mir-op-jmp)
          (= op mir_obj.mir-op-jcc)
          (= op mir_obj.mir-op-jmp-r)
          (= op mir_obj.mir-op-label)
          (= op mir_obj.mir-op-blk-label)
          (local-op? op))
        -1]
      [else
        (mir_obj.mir-code-reset! code)
        (mir_obj.mir-encode-instr! code (& ins))
        (if code.valid
          code.len
          -1)])))

(define (tail-end? [ins : mir_obj.MirInstr]) : bool
  (let
    [op : i64 (cast ins.op : i64)]
    (or
      (= op mir_obj.mir-op-ret)
      (and (= op mir_obj.mir-op-jmp-sym) (= (cast ins.flags : i64) 0)))))

(define (token-hash [syms : (& mir_strings.Vec)] [ins : mir_obj.MirInstr]) : i64
  (mix
    (instr-key ins)
    (if (>= (mir_obj.mir-instr-sym ins) 0)
      (mix
        (sym-hash (& (array-ref syms.slots (mir_obj.mir-instr-sym ins))))
        (mir_obj.mir-instr-rest ins))
      ins.imm)))

(define (same-token?
  [syms : (& mir_strings.Vec)]
  [x : mir_obj.MirInstr]
  [y : mir_obj.MirInstr]) : bool
  (and
    (= (instr-key x) (instr-key y))
    (= (mir_obj.mir-instr-rest x) (mir_obj.mir-instr-rest y))
    (or
      (< (mir_obj.mir-instr-sym x) 0)
      (string.eq
        (& (array-ref syms.slots (mir_obj.mir-instr-sym x)))
        (& (array-ref syms.slots (mir_obj.mir-instr-sym y)))))))

;; The token of instruction `k`: equal instructions (their symbols by name)
;; share one; a hash collision with another instruction stops the tail (-1).
(define (tail-token!
  [view : (& MirShrinkView)]
  [reps : (&mut mir_i64s.Vec)]
  [tokens : (&mut shrink_map.Map)]
  [k : i64]) : i64
  (let
    [ins : mir_obj.MirInstr (array-ref view.instrs.slots k)]
    [h : i64 (token-hash (& view.syms) ins)]
    [found : i64 (shrink_map.get-value-or tokens h -1)]
    (cond
      [(< found 0)
        (shrink_map.insert-ref! tokens h reps.len)
        (mir_i64s.push-ref! reps k)
        (- reps.len 1)]
      [(same-token?
          (& view.syms)
          (array-ref view.instrs.slots (array-ref reps.slots found))
          ins)
        found]
      [else -1])))

;; Cross-function identical tails (the size-mode legacy text pass
;; compiler-backend-outline-tails!, ELF only): a block ending in `ret` or a
;; tail `jmp` jumps into the first earlier block with the same straight-line
;; suffix of at least `tail-min-bytes` encoded bytes. A trie keyed by (parent
;; node, token) remembers the instruction that first reached each node. That
;; instruction is always emitted: a block cuts only at nodes it found, and all
;; nodes it created lie deeper. `fn-tail` marks anchors (1) and cuts
;; (-2 - anchor instruction). At -O2 (not `size?`) a warm function shares only
;; long suffixes containing a call or tail call. Sharing a call-free return
;; adds a taken branch to every execution of a warm leaf.
(define (merge-tails! [sink-address : i64] [size? : bool]) : unit
  (when (= sink-address 0) (return unit))
  (let
    [ptr
      (mir_obj.mir-data-sink-ptr
        (mir_obj.mir-data-sink-from-address sink-address))]
    [units : mir_fn_units.Vec
      (unsafe
        (deref ptr).fn-units)]
    [fold : mir_i64s.Vec
      (unsafe
        (deref ptr).fn-fold)]
    [view : MirShrinkView (shrink-view ptr)]
    [tokens : shrink_map.Map (shrink_map.with-capacity 4096)]
    [reps : mir_i64s.Vec (mir_i64s.with-capacity 4096)]
    [trie : shrink_map.Map (shrink_map.with-capacity 4096)]
    [node-instr : mir_i64s.Vec (mir_i64s.with-capacity 4096)]
    [cuts : mir_i64s.Vec (mir_i64s.new)]
    [code : mir_obj.MirCode (mir_obj.mir-code-new)]
    (for [f (iterator.range 0 units.len)]
      (let
        [fu (& (array-ref units.slots f))]
        (when
          (and
            (not fu.function-section)
            (or (= fold.len 0) (< (array-ref fold.slots f) 0)))
          (for [b (iterator.range 0 fu.block-count)]
            (let
              [lo : i64 (array-ref view.blocks.slots (+ fu.block-start b))]
              [hi : i64
                (if (< (+ b 1) fu.block-count)
                  (array-ref view.blocks.slots (+ fu.block-start (+ b 1)))
                  (+ fu.instr-start fu.instr-len))]
              [node : i64 0]
              [depth : i64 0]
              [bytes : i64 0]
              [share? : bool (or size? fu.cold?)]
              [minimum : i64
                (if share?
                  tail-min-bytes
                  19)]
              [best-at : i64 -1]
              [best-anchor : i64 -1]
              [k : i64 (- hi 1)]
              (when
                (and (> hi lo) (tail-end? (array-ref view.instrs.slots k)))
                (while (and (>= k lo) (< depth tail-max-depth))
                  (let
                    [ins (array-ref view.instrs.slots k)]
                    [op : i64 (cast ins.op : i64)]
                    [tok : i64
                      (tail-token! (& view) (&mut reps) (&mut tokens) k)]
                    [size : i64 (tail-bytes (&mut code) ins)]
                    (when (or (< tok 0) (< size 0)) (break))
                    (when
                      (or
                        (= op mir_obj.mir-op-call-sym)
                        (= op mir_obj.mir-op-jmp-sym))
                      (set! share? true))
                    (let
                      [key : i64 (bit-or (shl node 32) tok)]
                      [child : i64 (shrink_map.get-value-or (& trie) key 0)]
                      (+= depth 1)
                      (+= bytes size)
                      (if (= child 0)
                        (begin
                          (mir_i64s.push-ref! (&mut node-instr) k)
                          (set! node node-instr.len)
                          (shrink_map.insert-ref! (&mut trie) key node))
                        (begin
                          (set! node child)
                          (when
                            (and share? (>= bytes minimum))
                            (set! best-at k)
                            (set!
                              best-anchor
                              (array-ref node-instr.slots (- child 1))))))
                      (-= k 1))))
                (when
                  (>= best-at 0)
                  (mir_i64s.push-ref! (&mut cuts) best-at)
                  (mir_i64s.push-ref! (&mut cuts) best-anchor))))))))
    (when
      (> cuts.len 0)
      (let
        [tail : mir_i64s.Vec
          (in-arena
            (mir_obj.mir-data-sink-home-arena ptr)
            (mir_i64s.with-capacity view.instrs.len))]
        (for [_ (iterator.range 0 view.instrs.len)]
          (mir_i64s.push-ref! (&mut tail) 0))
        (for [c (iterator.range 0 (/ cuts.len 2))]
          (let
            [at : i64 (array-ref cuts.slots (* 2 c))]
            [anchor : i64 (array-ref cuts.slots (+ (* 2 c) 1))]
            (set! (array-ref tail.slots anchor) 1)
            (set! (array-ref tail.slots at) (- -2 anchor))))
        (unsafe
          (set! (deref ptr).fn-tail tail))))))

(define rsp : i64
  4)

;; A private helper uses no ABI entry, spills or nested calls. The call/ret
;; pair preserves flags and registers, and rebasing restores the original
;; memory alignment. Only the original instructions may clobber live state.
(define (outlinable? [ins : mir_obj.MirInstr]) : bool
  (let
    [op : i64 (cast ins.op : i64)]
    (not
      (or
        (= op mir_obj.mir-op-call-sym)
        (= op mir_obj.mir-op-call-helper)
        (= op mir_obj.mir-op-jmp-sym)
        (= op mir_obj.mir-op-ret)
        (= op mir_obj.mir-op-push-r)
        (= op mir_obj.mir-op-pop-r)
        (= op mir_obj.mir-op-leave)
        (= op mir_obj.mir-op-ud2)
        (= (cast ins.dst : i64) rsp)
        (= (cast ins.src2 : i64) rsp)
        (and (= (cast ins.src1 : i64) rsp) (not (mir_obj.mir-op-mem? op)))))))

;; `ins` as a helper runs it: the return address lies between %rsp and the
;; caller's slots.
(define (in-helper [ins : mir_obj.MirInstr]) : mir_obj.MirInstr
  (if (and
    (= (cast ins.src1 : i64) rsp)
    (mir_obj.mir-op-mem? (cast ins.op : i64)))
    (mir_obj.mir-instr-rebase ins rsp 8)
    ins))

(define (copy-ins? [ins : mir_obj.MirInstr]) : bool
  (and
    (or
      (= (cast ins.op : i64) mir_obj.mir-op-load-xmm)
      (= (cast ins.op : i64) mir_obj.mir-op-store-xmm))
    (= (cast ins.flags : i64) mir_obj.mir-xmm-copy-flag)))

;; A function whose frame is the red zone cannot call.
(define (outline-unit?
  [instrs : (& mir_instrs.Vec)]
  [fu : (& mir_obj.MirFunctionUnit)]) : bool
  (and
    (not fu.function-section)
    (< fu.debug-fn 0)
    (< fu.seh-push-count 0)
    (not
      (any? [k (iterator.range fu.instr-start (+ fu.instr-start fu.instr-len))]
        (let
          [ins : mir_obj.MirInstr (array-ref instrs.slots k)]
          [op : i64 (cast ins.op : i64)]
          (and
            (= (cast ins.src1 : i64) rsp)
            (mir_obj.mir-op-mem? op)
            (or
              ;; A dynamic index can reach below %rsp even with positive disp.
              (!=
                (cast
                  (if (or
                    (= op mir_obj.mir-op-store-r)
                    (= op mir_obj.mir-op-store-i)
                    (= op mir_obj.mir-op-test-mi)
                    (= op mir_obj.mir-op-store-xmm))
                    ins.dst
                    ins.src2)
                  : i64)
                mir_obj.mir-no-reg)
              (< (mir_obj.mir-instr-disp ins) 0)
              (> (mir_obj.mir-instr-disp ins) 2147483639))))))))

;; Outline the repeated straight-line runs of the sink's cold functions, and
;; repeated block copies of any function. Each helper is a MIR function
;; (its run, then `ret`), each occurrence a `call` to it.
(define (outline-runs! [sink-address : i64]) : unit
  (when (= sink-address 0) (return unit))
  (let
    [ptr
      (mir_obj.mir-data-sink-ptr
        (mir_obj.mir-data-sink-from-address sink-address))]
    (when
      (unsafe
        (deref ptr).coff)
      (return unit))
    (outline-elf-runs! ptr)))

(define (outline-elf-runs! [ptr : (MutPtr mir_obj.MirDataSinkData)]) : unit
  (let
    [view : MirShrinkView (shrink-view ptr)]
    [units : mir_fn_units.Vec
      (unsafe
        (deref ptr).fn-units)]
    [fold : mir_i64s.Vec
      (unsafe
        (deref ptr).fn-fold)]
    [st : miner.CompilerBackendOutline (miner.compiler-backend-outline-empty)]
    [reps : mir_i64s.Vec (mir_i64s.with-capacity 4096)]
    [tokens : shrink_map.Map (shrink_map.with-capacity 4096)]
    [at : mir_i64s.Vec (mir_i64s.with-capacity 4096)]
    [code : mir_obj.MirCode (mir_obj.mir-code-new)]
    (mir_i64s.push-ref! (&mut st.block-fn) 0)
    (mir_i64s.push-ref! (&mut st.fn-flags) 0)
    (for [f (iterator.range 0 units.len)]
      (let
        [fu (& (array-ref units.slots f))]
        (when
          (and
            (or (= fold.len 0) (< (array-ref fold.slots f) 0))
            (outline-unit? (& view.instrs) fu))
          (let
            [b : i64 0]
            [lo : i64 fu.instr-start]
            [hi : i64 (+ fu.instr-start fu.instr-len)]
            ;; Leave the final straight-line return sequence to ELF tail
            ;; sharing. Otherwise its one surviving copy calls a helper.
            (when
              (and (> hi lo) (tail-end? (array-ref view.instrs.slots (- hi 1))))
              (-= hi 1)
              (while (> hi lo)
                (let
                  [ins (array-ref view.instrs.slots (- hi 1))]
                  (unless
                    (or
                      (= (cast ins.op : i64) mir_obj.mir-op-pop-r)
                      (and (outlinable? ins) (not (copy-ins? ins))))
                    (break))
                  (-= hi 1))))
            (for [k (iterator.range lo hi)]
              (while (and
                (< b fu.block-count)
                (<= (array-ref view.blocks.slots (+ fu.block-start b)) k))
                (miner.compiler-backend-outline-separate! (&mut st))
                (+= b 1))
              (let
                [ins : mir_obj.MirInstr (array-ref view.instrs.slots k)]
                [size : i64
                  (if (and (or fu.cold? (copy-ins? ins)) (outlinable? ins))
                    (tail-bytes (&mut code) ins)
                    -1)]
                [tok : i64
                  (if (> size 0)
                    (tail-token! (& view) (&mut reps) (&mut tokens) k)
                    -1)]
                (if (< tok 0)
                  (miner.compiler-backend-outline-separate! (&mut st))
                  (begin
                    (when
                      (= tok st.token-bytes.len)
                      (mir_i64s.push-ref! (&mut st.token-line) k)
                      (mir_i64s.push-ref! (&mut st.token-bytes) size)
                      (mir_i64s.push-ref!
                        (&mut st.token-helper)
                        (tail-bytes (&mut code) (in-helper ins))))
                    (mir_i64s.push-ref! (&mut st.seq) tok)
                    (mir_i64s.push-ref! (&mut st.seq-line) at.len)
                    (mir_i64s.push-ref! (&mut at) k)
                    (mir_i64s.push-ref! (&mut st.block) 0)
                    (mir_i64s.push-ref! (&mut st.edit) 0)))))
            (miner.compiler-backend-outline-separate! (&mut st))))))
    (miner.compiler-backend-outline-select! (&mut st))
    (when (> st.helper-pos.len 0) (apply-outlines! ptr (& st) (& at)))))

(define (apply-outlines!
  [ptr : (MutPtr mir_obj.MirDataSinkData)]
  [st : (& miner.CompilerBackendOutline)]
  [at : (& mir_i64s.Vec)]) : unit
  (let
    [instrs : mir_instrs.Vec
      (unsafe
        (deref ptr).fn-instrs)]
    [blocks : mir_i64s.Vec
      (unsafe
        (deref ptr).fn-block-starts)]
    [units : mir_fn_units.Vec
      (unsafe
        (deref ptr).fn-units)]
    [fold : mir_i64s.Vec
      (unsafe
        (deref ptr).fn-fold)]
    [helpers : i64 st.helper-pos.len]
    ;; The helper bodies, read before their occurrences go.
    [bodies : mir_instrs.Vec (mir_instrs.with-capacity 1024)]
    [gone : (__tl_dyn-array bool) (none-gone instrs.len)]
    (for [h (iterator.range 0 helpers)]
      (for [q (iterator.range 0 (array-ref st.helper-len.slots h))]
        (mir_instrs.push-ref!
          (&mut bodies)
          (in-helper
            (array-ref
              instrs.slots
              (array-ref
                at.slots
                (array-ref
                  st.seq-line.slots
                  (+ (array-ref st.helper-pos.slots h) q))))))))
    (for [e (iterator.range 0 at.len)]
      (let
        [edit : i64 (array-ref st.edit.slots e)]
        (cond
          [(= edit 0) unit]
          [(= edit 1) (set! (array-ref gone (array-ref at.slots e)) true)]
          [else
            (set!
              (array-ref instrs.slots (array-ref at.slots e))
              (mir_obj.mir-branch
                mir_obj.mir-op-call-helper
                0
                (- (/ (- edit 3) 4) 1)))])))
    (drop-instrs! (&mut instrs) (&mut blocks) (&mut units) (& gone))
    (in-arena
      (mir_obj.mir-data-sink-home-arena ptr)
      (let
        [from : i64 0]
        (for [h (iterator.range 0 helpers)]
          (let
            [len : i64 (array-ref st.helper-len.slots h)]
            (mir_i64s.push-ref! (&mut blocks) instrs.len)
            (when (> fold.len 0) (mir_i64s.push-ref! (&mut fold) -1))
            (mir_fn_units.push-ref!
              (&mut units)
              (mir_obj.MirFunctionUnit
                ""
                h
                false
                true
                1
                instrs.len
                (+ len 1)
                (- blocks.len 1)
                1
                -1
                0
                0
                0
                0
                -1))
            (for [q (iterator.range from (+ from len))]
              (mir_instrs.push-ref! (&mut instrs) (array-ref bodies.slots q)))
            (+= from len)
            (mir_instrs.push-ref!
              (&mut instrs)
              (mir_obj.mir-branch mir_obj.mir-op-ret 0 0))))))
    (unsafe
      (set! (deref ptr).fn-instrs instrs)
      (set! (deref ptr).fn-block-starts blocks)
      (set! (deref ptr).fn-units units)
      (set! (deref ptr).fn-fold fold))))

(define (none-gone [n : i64]) : (__tl_dyn-array bool)
  (let
    [gone : (__tl_dyn-array bool) (__tl_make-array bool n)]
    (for [k (iterator.range 0 n)]
      (set! (array-ref gone k) false))
    gone))

;; Remove the instructions flagged in `gone`, in place, keeping every block
;; and function at its first instruction left.
(define (drop-instrs!
  [instrs : (&mut mir_instrs.Vec)]
  [blocks : (&mut mir_i64s.Vec)]
  [units : (&mut mir_fn_units.Vec)]
  [gone : (& (__tl_dyn-array bool))]) : unit
  (let
    [wp : i64 0]
    (for [f (iterator.range 0 units.len)]
      (let
        [lo : i64 (array-ref units.slots f).instr-start]
        [hi : i64 (+ lo (array-ref units.slots f).instr-len)]
        [b : i64 (array-ref units.slots f).block-start]
        [bhi : i64 (+ b (array-ref units.slots f).block-count)]
        (set! (array-ref units.slots f).instr-start wp)
        (for [k (iterator.range lo hi)]
          (while (and (< b bhi) (= (array-ref blocks.slots b) k))
            (set! (array-ref blocks.slots b) wp)
            (+= b 1))
          (unless
            (array-ref gone k)
            (set! (array-ref instrs.slots wp) (array-ref instrs.slots k))
            (+= wp 1)))
        (while (< b bhi)
          (set! (array-ref blocks.slots b) wp)
          (+= b 1))
        (set!
          (array-ref units.slots f).instr-len
          (- wp (array-ref units.slots f).instr-start))))
    (set! instrs.len wp)))