;# benchmarks/large_multimod_ir/ir_frontend.tl - Deterministic typed IR/DSL program builder.
(module ir_frontend)

(import ir_types)
(import ir_access)
(import ir_buf)

(define (ir-emit-builtin-types! [m : (&mut m ir_buf.IrModule)]) : unit
  (let
    [_0 : i64
      (ir_buf.ir-type-buf-push!
        (&mut m.types)
        (ir_types.IrTypeDesc 0 32 4 1 0 1 0 1))]
    [_1 : i64
      (ir_buf.ir-type-buf-push!
        (&mut m.types)
        (ir_types.IrTypeDesc 1 64 8 1 0 3 1 1))]
    [_2 : i64
      (ir_buf.ir-type-buf-push!
        (&mut m.types)
        (ir_types.IrTypeDesc 2 32 4 1 1 5 0 1))]
    [_3 : i64
      (ir_buf.ir-type-buf-push!
        (&mut m.types)
        (ir_types.IrTypeDesc 3 64 8 1 1 7 1 1))]
    [_4 : i64
      (ir_buf.ir-type-buf-push!
        (&mut m.types)
        (ir_types.IrTypeDesc 4 8 1 1 2 9 0 0))]
    [_5 : i64
      (ir_buf.ir-type-buf-push!
        (&mut m.types)
        (ir_types.IrTypeDesc 5 64 8 1 3 11 2 2))]
    [_6 : i64
      (ir_buf.ir-type-buf-push!
        (&mut m.types)
        (ir_types.IrTypeDesc 6 128 16 4 4 13 3 3))]
    [_7 : i64
      (ir_buf.ir-type-buf-push!
        (&mut m.types)
        (ir_types.IrTypeDesc 7 64 8 2 5 15 1 2))]
    unit))

(define (ir-choose-opcode [rng : u64] [slot : i64] [depth : i32]) : i32
  (let
    [r : i32 (cast (bit-and (shr rng 16) 15) : i32)]
    (cond
      [(< slot 2) ir_types.op-const]
      [(and (= slot 2) (> depth 0)) ir_types.op-phi]
      [(= r 0) ir_types.op-add]
      [(= r 1) ir_types.op-sub]
      [(= r 2) ir_types.op-mul]
      [(= r 3) ir_types.op-xor]
      [(= r 4) ir_types.op-and]
      [(= r 5) ir_types.op-or]
      [(= r 6) ir_types.op-shl]
      [(= r 7) ir_types.op-shr]
      [(= r 8) ir_types.op-cmp-lt]
      [(= r 9) ir_types.op-cmp-eq]
      [(= r 10) ir_types.op-select]
      [(= r 11) ir_types.op-load]
      [(= r 12) ir_types.op-store]
      [(= r 13) ir_types.op-add]
      [(= r 14) ir_types.op-mul]
      [else ir_types.op-call-pure])))

(define (ir-build-function!
  [m : (&mut m ir_buf.IrModule)]
  [fn-idx : i64]
  [blocks-per-fn : i64]
  [seed : u64]) : u64
  (let
    [rng : u64 seed]
    [fn-block-base : i32 (cast m.blocks.len : i32)]
    [fn-instr-base : i32 (cast m.instrs.len : i32)]
    [b : i64 0]
    (while (< b blocks-per-fn)
      (let
        [bid : i32 (+ fn-block-base (cast b : i32))]
        [phase : i64 (% b 6)]
        [depth : i32
          (cond
            [(or (= phase 2) (= phase 3) (= phase 4)) 1]
            [(= phase 5)
              (if (= (bit-and fn-idx 1) 1)
                2
                0)]
            [else 0])]
        [weight : i32 (cond [(= depth 2) 32] [(= depth 1) 8] [else 1])]
        [succ0 : i32
          (if (< (+ b 1) blocks-per-fn)
            (+ bid 1)
            -1)]
        [succ1 : i32
          (cond
            [(and (= phase 1) (< (+ b 2) blocks-per-fn)) (+ bid 2)]
            [(and (= phase 4) (>= b 2)) (- bid 2)]
            [else -1])]
        [dom : i32
          (if (= b 0)
            bid
            (if (= phase 3)
              (- bid 2)
              (- bid 1)))]
        [start-idx : i32 (cast m.instrs.len : i32)]
        [inst-count : i64 (+ 8 (cast (bit-and (+ fn-idx b) 3) : i64))]
        [s : i64 0]
        (while (< s inst-count)
          (set! rng (ir_access.ir-next-rng rng))
          (let
            [id : i32 (cast m.instrs.len : i32)]
            [op : i32 (ir-choose-opcode rng s depth)]
            [ty : i32 (cast (bit-and (shr rng 24) 7) : i32)]
            [avail : i32 (- id fn-instr-base)]
            [lhs : i32
              (cond
                [(= op ir_types.op-const) -1]
                [(<= avail 0) -1]
                [(and
                    (> depth 0)
                    (= (bit-and s 3) 0)
                    (> start-idx fn-instr-base))
                  (+
                    fn-instr-base
                    (cast
                      (%
                        (cast (shr rng 8) : i64)
                        (cast (- start-idx fn-instr-base) : i64))
                      : i32))]
                [else
                  (+
                    fn-instr-base
                    (cast (% (cast (shr rng 8) : i64) (cast avail : i64)) : i32))])]
            [rhs : i32
              (cond
                [(= op ir_types.op-const) -1]
                [(<= avail 0) -1]
                [(and
                    (> depth 0)
                    (= (bit-and s 3) 0)
                    (> start-idx fn-instr-base))
                  (+
                    fn-instr-base
                    (cast
                      (%
                        (cast (shr rng 32) : i64)
                        (cast (- start-idx fn-instr-base) : i64))
                      : i32))]
                [else
                  (+
                    fn-instr-base
                    (cast
                      (% (cast (shr rng 32) : i64) (cast avail : i64))
                      : i32))])]
            [raw-aux : i64 (cast (bit-and (shr rng 40) 255) : i64)]
            [aux : i64
              (if (= op ir_types.op-mul)
                (cond
                  [(= (bit-and raw-aux 3) 0) 2]
                  [(= (bit-and raw-aux 3) 1) 4]
                  [(= (bit-and raw-aux 3) 2) 8]
                  [else (+ raw-aux 3)])
                (- raw-aux 96))]
            [flags : u32
              (bit-or
                ir_types.flag-live
                (cond
                  [(= op ir_types.op-const) ir_types.flag-const-val]
                  [(or (= op ir_types.op-load) (= op ir_types.op-store))
                    ir_types.flag-side-effect]
                  [else 0]))]
            [rc : i32 (ir_access.ir-reg-class-for ty op)]
            [vreg-id : i32 (cast m.vregs.len : i32)]
            [cost : i32 (ir_access.ir-mir-latency op ty flags)]
            [vr : ir_types.IrVreg
              (ir_types.IrVreg
                vreg-id
                ty
                id
                0
                0
                rc
                -1
                -1
                (bit-and vreg-id 15)
                1)]
            [inst : ir_types.IrInstr
              (ir_types.IrInstr id op ty bid lhs rhs aux flags vreg-id cost 0 0)]
            [_vi : i64 (ir_buf.ir-vreg-buf-push! (&mut m.vregs) vr)]
            [_ii : i64 (ir_buf.ir-instr-buf-push! (&mut m.instrs) inst)]
            (set! m.stats.instrs-emitted (+ m.stats.instrs-emitted 1)))
          (set! s (+ s 1)))
        (let
          [blk : ir_types.IrBlock
            (ir_types.IrBlock
              bid
              start-idx
              (cast inst-count : i32)
              succ0
              succ1
              (if (= b 0)
                0
                1)
              dom
              depth
              weight
              0
              0
              (if (> depth 0)
                2
                1))]
          [_bi : i64 (ir_buf.ir-block-buf-push! (&mut m.blocks) blk)]
          (when
            (>= succ0 0)
            (let
              [_e0 : i64
                (ir_buf.ir-edge-buf-push!
                  (&mut m.edges)
                  (ir_types.IrEdge bid succ0 weight 0 0 1))]
              unit))
          (when
            (>= succ1 0)
            (let
              [is-be : i32
                (if (<= succ1 bid)
                  1
                  0)]
              [_e1 : i64
                (ir_buf.ir-edge-buf-push!
                  (&mut m.edges)
                  (ir_types.IrEdge bid succ1 (+ weight 2) 1 is-be 3))]
              unit))))
      (set! b (+ b 1)))
    rng))

(define (ir-build-program!
  [m : (&mut m ir_buf.IrModule)]
  [num-funcs : i64]
  [blocks-per-fn : i64]
  [round : i64]) : unit
  (ir_buf.ir-module-reset-for-round! m)
  (ir-emit-builtin-types! m)
  (let
    [rng : u64
      (bit-xor
        0x243f6a8885a308d3
        (* (+ (cast round : u64) 1) 0x9e3779b97f4a7c15))]
    [f : i64 0]
    (while (< f num-funcs)
      (set! rng (ir-build-function! m f blocks-per-fn rng))
      (set! f (+ f 1)))
    ;; Update exact predecessor counts from emitted edges
    (let
      [ecount : i64 m.edges.len]
      [blen : i64 m.blocks.len]
      [esl (ir_buf.ir-edge-view (& m.edges))]
      [bsl (ir_buf.ir-block-view-mut (&mut m.blocks))]
      [i : i64 0]
      (while (< i blen)
        (set! (array-ref bsl i).pred-count 0)
        (set! i (+ i 1)))
      (set! i 0)
      (while (< i ecount)
        (let
          [dst : i64 (cast (array-ref esl i).dst : i64)]
          (when
            (and (>= dst 0) (< dst blen))
            (set!
              (array-ref bsl dst).pred-count
              (+ (array-ref bsl dst).pred-count 1))))
        (set! i (+ i 1))))))