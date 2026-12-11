;; compiler_x64_mir_shrink.tl - Closed-image size passes over the committed
;; typed MIR functions of a data sink. They are encoded after the legacy text
;; closed-image passes ran, so they plan their own:
;; - identical code folding: functions whose MirInstr streams, blocks, SEH
;;   shape and abort rows match (up to their own symbol and function-local
;;   label numbering) keep the first body, and the other symbol becomes an
;;   alias of it (`fn-fold`), unless the image can observe its address;
;; - cross-function identical tails (`fn-tail`, ELF size mode): a block
;;   suffix ending in `ret` or a tail `jmp` jumps into an earlier copy.
;; compiler_x64_mir_object applies both plans while encoding.
(import compiler_backend_runtime_prune as runtime_prune)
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

(define (sym-hash [name : (& str)]) : i64
  (runtime_prune.fold-symbol-hash name))

(define (mix [h : i64] [v : i64]) : i64
  (+ (* h 1099511628211) v))

(define (local-op? [op : i64]) : bool
  (or (= op mir_obj.mir-op-jcc-local) (= op mir_obj.mir-op-local)))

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
      [(mir_obj.mir-op-sym-ref? op)
        (let
          [name (& (array-ref syms.slots ins.imm))]
          (if (string.eq name (& fu.symbol))
            0
            (sym-hash name)))]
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
      [(mir_obj.mir-op-sym-ref? op)
        (let
          [xn (& (array-ref view.syms.slots x.imm))]
          [yn (& (array-ref view.syms.slots y.imm))]
          [xself : bool (string.eq xn (& a.symbol))]
          [yself : bool (string.eq yn (& b.symbol))]
          (and (= xself yself) (or xself (string.eq xn yn))))]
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
            (mir_obj.mir-op-sym-ref? op)
            (!= op mir_obj.mir-op-call-sym)
            (!= op mir_obj.mir-op-jmp-sym))
          (shrink_map.insert-ref!
            (&mut taken)
            (sym-hash (& (array-ref view.syms.slots ins.imm)))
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
    [instrs : mir_instrs.Vec
      (unsafe
        (deref ptr).fn-instrs)]
    [blocks : mir_i64s.Vec
      (unsafe
        (deref ptr).fn-block-starts)]
    [syms : mir_strings.Vec
      (unsafe
        (deref ptr).fn-syms)]
    [rows : mir_rows.Vec
      (unsafe
        (deref ptr).fn-rows)]
    [view : MirShrinkView (MirShrinkView instrs blocks syms rows)]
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
      [(or (= op mir_obj.mir-op-call-sym) (= op mir_obj.mir-op-jmp-sym))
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
    (if (mir_obj.mir-op-sym-ref? (cast ins.op : i64))
      (sym-hash (& (array-ref syms.slots ins.imm)))
      ins.imm)))

(define (same-token?
  [syms : (& mir_strings.Vec)]
  [x : mir_obj.MirInstr]
  [y : mir_obj.MirInstr]) : bool
  (and
    (= (instr-key x) (instr-key y))
    (if (mir_obj.mir-op-sym-ref? (cast x.op : i64))
      (string.eq
        (& (array-ref syms.slots x.imm))
        (& (array-ref syms.slots y.imm)))
      (= x.imm y.imm))))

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
;; (-2 - anchor instruction).
(define (merge-tails! [sink-address : i64]) : unit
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
    [view : MirShrinkView
      (unsafe
        (MirShrinkView
          (deref ptr).fn-instrs
          (deref ptr).fn-block-starts
          (deref ptr).fn-syms
          (deref ptr).fn-rows))]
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
              [best-at : i64 -1]
              [best-anchor : i64 -1]
              [k : i64 (- hi 1)]
              (when
                (and (> hi lo) (tail-end? (array-ref view.instrs.slots k)))
                (while (and (>= k lo) (< depth tail-max-depth))
                  (let
                    [tok : i64
                      (tail-token! (& view) (&mut reps) (&mut tokens) k)]
                    [size : i64
                      (tail-bytes (&mut code) (array-ref view.instrs.slots k))]
                    (when (or (< tok 0) (< size 0)) (break))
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
                            (>= bytes tail-min-bytes)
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