;# benchmarks/large_multimod_ir/ir_access.tl - Single-block >12-IR getters and shared multi-ref helpers.
(module ir_access)

(import ir_types)

(define (ir-fnv-mix [h : u64] [v : u64]) : u64
  (* (bit-xor h v) ir_types.ir-hash-prime))

(define (ir-next-rng [state : u64]) : u64
  (+ (* state 6364136223846793005) 1442695040888963407))

;; --- Single-block >12 IR getters (no branches, no bounds checks) ---
(define (ir-instr-gvn-key [inst : (& inst ir_types.IrInstr)]) : u64
  (let
    [op-w : u64 (cast (cast inst.op : i64) : u64)]
    [ty-w : u64 (cast (cast inst.ty : i64) : u64)]
    [lhs-w : u64 (bit-and (cast (cast inst.lhs : i64) : u64) 0xffffffff)]
    [rhs-w : u64 (bit-and (cast (cast inst.rhs : i64) : u64) 0xffffffff)]
    [fl-w : u64 (cast (bit-and inst.flags 63) : u64)]
    [aux-w : u64 (cast inst.aux : u64)]
    [h0 : u64 (bit-or (shl op-w 56) (bit-or (shl ty-w 48) (shl fl-w 40)))]
    [h1 : u64 (bit-xor h0 (bit-or (shl lhs-w 20) rhs-w))]
    [h2 : u64 (* (bit-xor h1 aux-w) 0x9e3779b97f4a7c15)]
    (bit-xor h2 (shr h2 29))))

(define (ir-instr-cost-word [inst : (& inst ir_types.IrInstr)]) : i64
  (let
    [op-c : i64 (+ (cast inst.op : i64) 2)]
    [ty-c : i64 (+ (cast inst.ty : i64) 1)]
    [use-c : i64 (cast inst.use-count : i64)]
    [base-c : i64 (cast inst.cost : i64)]
    [fl-c : i64 (cast (bit-and inst.flags 31) : i64)]
    [mk-c : i64 (bit-and (cast inst.stage-mark : i64) 15)]
    [aux-c : i64 (bit-and (cast (cast inst.aux : u64) : i64) 63)]
    (+
      (* op-c 3)
      (+ (* ty-c 2) (+ (* use-c 5) (+ base-c (+ fl-c (+ mk-c aux-c))))))))

(define (ir-instr-digest [inst : (& inst ir_types.IrInstr)]) : u64
  (let
    [w0 : u64
      (bit-xor
        (cast (cast inst.id : i64) : u64)
        (shl (cast (cast inst.op : i64) : u64) 17))]
    [w1 : u64
      (bit-xor
        (shl (cast (cast inst.ty : i64) : u64) 23)
        (shl (cast (cast inst.block : i64) : u64) 7))]
    [w2 : u64
      (bit-xor
        (cast (cast inst.lhs : i64) : u64)
        (shl (cast (cast inst.rhs : i64) : u64) 13))]
    [w3 : u64 (bit-xor (cast inst.aux : u64) (shl (cast inst.flags : u64) 31))]
    [w4 : u64
      (bit-xor
        (cast (cast inst.vreg : i64) : u64)
        (bit-xor
          (shl (cast (cast inst.cost : i64) : u64) 11)
          (shl (cast (cast inst.use-count : i64) : u64) 27)))]
    [mix : u64
      (*
        (bit-xor (bit-xor w0 w1) (bit-xor w2 (bit-xor w3 w4)))
        0xbf58476d1ce4e5b9)]
    (bit-xor mix (shr mix 31))))

(define (ir-type-layout-word [td : (& td ir_types.IrTypeDesc)]) : u64
  (let
    [w : u64 (cast (cast td.width-bits : i64) : u64)]
    [a : u64 (cast (cast td.align-bytes : i64) : u64)]
    [l : u64 (cast (cast td.lanes : i64) : u64)]
    [k : u64 (cast (cast td.kind : i64) : u64)]
    [f : u64 (cast td.flags : u64)]
    [ab : u64 (cast (cast td.abi-class : i64) : u64)]
    [cb : u64 (cast (cast td.cost-bias : i64) : u64)]
    [p0 : u64 (bit-or w (bit-or (shl a 10) (shl l 18)))]
    [p1 : u64 (bit-or (shl k 26) (bit-or (shl ab 34) (shl cb 42)))]
    (bit-xor (bit-or p0 p1) (* f 0x517cc1b727220a95))))

(define (ir-block-metric-word [blk : (& blk ir_types.IrBlock)]) : u64
  (let
    [len-w : u64 (cast (cast blk.len : i64) : u64)]
    [pred-w : u64 (cast (cast blk.pred-count : i64) : u64)]
    [dom-w : u64 (cast (cast blk.dom : i64) : u64)]
    [dep-w : u64 (cast (cast blk.loop-depth : i64) : u64)]
    [wt-w : u64 (cast (cast blk.exec-weight : i64) : u64)]
    [fl-w : u64 (cast blk.flags : u64)]
    [a : u64
      (bit-xor
        (bit-or (shl dep-w 48) (shl wt-w 32))
        (bit-or (shl len-w 16) pred-w))]
    [b : u64
      (bit-xor blk.live-in (bit-xor (shl blk.live-out 5) (shl dom-w 11)))]
    [c : u64 (* (bit-xor a (bit-xor b fl-w)) 0x94d049bb133111eb)]
    (bit-xor c (shr c 27))))

(define (ir-vreg-priority-word [vr : (& vr ir_types.IrVreg)]) : i64
  (let
    [u : i64 (cast vr.use-count : i64)]
    [lu : i64 (cast vr.loop-uses : i64)]
    [rc : i64 (cast vr.reg-class : i64)]
    [ty : i64 (cast vr.ty : i64)]
    [ht : i64 (bit-and (cast vr.hint : i64) 15)]
    [fl : i64 (cast (bit-and vr.flags 15) : i64)]
    [def-w : i64 (bit-and (cast vr.def-instr : i64) 255)]
    (+ (* lu 17) (+ (* u 5) (+ (* rc 7) (+ (* ty 3) (+ ht (+ fl def-w))))))))

(define (ir-mir-encode-word [mop : (& mop ir_types.IrMirOp)]) : u64
  (let
    [op-w : u64 (bit-and (cast (cast mop.opcode : i64) : u64) 255)]
    [d-w : u64 (bit-and (cast (cast mop.dst-reg : i64) : u64) 63)]
    [s0-w : u64 (bit-and (cast (cast mop.src0-reg : i64) : u64) 63)]
    [s1-w : u64 (bit-and (cast (cast mop.src1-reg : i64) : u64) 63)]
    [bk-w : u64 (bit-and (cast (cast mop.block : i64) : u64) 1023)]
    [lat-w : u64 (bit-and (cast (cast mop.latency : i64) : u64) 31)]
    [fl-w : u64 (cast mop.flags : u64)]
    [head : u64
      (bit-or
        op-w
        (bit-or
          (shl d-w 8)
          (bit-or
            (shl s0-w 14)
            (bit-or (shl s1-w 20) (bit-or (shl bk-w 26) (shl lat-w 36))))))]
    [imm-w : u64 (cast mop.imm : u64)]
    (* (bit-xor head (bit-xor imm-w (shl fl-w 19))) 0x9e3779b97f4a7c15)))

(define (ir-edge-priority [e : (& e ir_types.IrEdge)]) : i64
  (let
    [s : i64 (cast e.src : i64)]
    [d : i64 (cast e.dst : i64)]
    [w : i64 (cast e.weight : i64)]
    [k : i64 (cast e.kind : i64)]
    [be : i64 (cast e.backedge : i64)]
    [fl : i64 (cast (bit-and e.flags 31) : i64)]
    (+ (* w 11) (+ (* be 64) (+ (* k 13) (+ (bit-xor s d) fl))))))

;; --- Shared multi-ref compiler helpers (refs >> 4 across pipeline) ---
(define (ir-mask-for-width [v : u64] [width : i32]) : u64
  (cond
    [(<= width 8) (bit-and v 0xff)]
    [(<= width 16) (bit-and v 0xffff)]
    [(<= width 32) (bit-and v 0xffffffff)]
    [else v]))

(define (ir-fold-alu [op : i32] [a : i64] [b : i64] [width : i32]) : i64
  (let
    [ua : u64 (cast a : u64)]
    [ub : u64 (cast b : u64)]
    [sh : u64 (bit-and ub 31)]
    [res : u64
      (cond
        [(= op ir_types.op-add) (+ ua ub)]
        [(= op ir_types.op-sub) (- ua ub)]
        [(= op ir_types.op-mul) (* ua ub)]
        [(= op ir_types.op-xor) (bit-xor ua ub)]
        [(= op ir_types.op-and) (bit-and ua ub)]
        [(= op ir_types.op-or) (bit-or ua ub)]
        [(= op ir_types.op-shl) (shl ua sh)]
        [(= op ir_types.op-shr) (shr ua sh)]
        [(= op ir_types.op-cmp-lt)
          (if (< a b)
            1
            0)]
        [(= op ir_types.op-cmp-eq)
          (if (= a b)
            1
            0)]
        [(= op ir_types.op-select)
          (if (!= (bit-and ua 1) 0)
            ua
            ub)]
        [else (bit-xor ua (+ ub 1))])]
    (cast (ir-mask-for-width res width) : i64)))

(define (ir-op-is-pure? [op : i32] [flags : u32]) : bool
  (and
    (= (bit-and flags ir_types.flag-side-effect) 0)
    (!= op ir_types.op-load)
    (!= op ir_types.op-store)
    (!= op ir_types.op-phi)))

(define (ir-op-is-commutative? [op : i32]) : bool
  (or
    (= op ir_types.op-add)
    (= op ir_types.op-mul)
    (= op ir_types.op-xor)
    (= op ir_types.op-and)
    (= op ir_types.op-or)
    (= op ir_types.op-cmp-eq)))

(define (ir-canon-pair [op : i32] [lhs : i32] [rhs : i32]) : i64
  (let
    [swap? : bool (and (ir-op-is-commutative? op) (> lhs rhs))]
    [lo : i32
      (if swap?
        rhs
        lhs)]
    [hi : i32
      (if swap?
        lhs
        rhs)]
    [ulo : u64 (bit-and (cast (cast lo : i64) : u64) 0xffffffff)]
    [uhi : u64 (bit-and (cast (cast hi : i64) : u64) 0xffffffff)]
    (cast (bit-or (shl ulo 32) uhi) : i64)))

(define (ir-strength-score [op : i32] [aux : i64] [depth : i32]) : i32
  (let
    [d : i32 (+ depth 1)]
    [small-mask : i64 (bit-and (cast (cast aux : u64) : i64) 15)]
    (cond
      [(= op ir_types.op-mul)
        (if (or (= small-mask 2) (= small-mask 4) (= small-mask 8))
          (* d 6)
          (* d 2))]
      [(or (= op ir_types.op-shl) (= op ir_types.op-shr)) (* d 3)]
      [(or (= op ir_types.op-add) (= op ir_types.op-sub)) (* d 2)]
      [else d])))

(define (ir-type-compat? [t0 : i32] [t1 : i32] [op : i32]) : bool
  (cond
    [(= t0 t1) true]
    [(or (= op ir_types.op-cmp-lt) (= op ir_types.op-cmp-eq)) true]
    [(or (= op ir_types.op-select) (= op ir_types.op-phi))
      (= (bit-and t0 3) (bit-and t1 3))]
    [else (< (+ t0 t1) (* ir_types.ir-type-count 2))]))

(define (ir-reg-class-for [ty : i32] [op : i32]) : i32
  (cond
    [(= op ir_types.op-load) 2]
    [(= op ir_types.op-store) 2]
    [(= ty 6) 3]
    [(= ty 5) 2]
    [(or (= ty 1) (= ty 3) (= ty 7)) 1]
    [else 0]))

(define (ir-instr-can-hoist?
  [inst : (& inst ir_types.IrInstr)]
  [blk : (& blk ir_types.IrBlock)]) : bool
  (and
    (> blk.loop-depth 0)
    (ir-op-is-pure? inst.op inst.flags)
    (= (bit-and inst.flags ir_types.flag-hoisted) 0)
    (< inst.lhs blk.start-idx)
    (< inst.rhs blk.start-idx)))

(define (ir-mir-latency [op : i32] [ty : i32] [flags : u32]) : i32
  (let
    [base : i32
      (cond
        [(= op ir_types.op-mul) 3]
        [(= op ir_types.op-load) 4]
        [(= op ir_types.op-store) 2]
        [(= op ir_types.op-call-pure) 5]
        [(or
            (= op ir_types.op-select)
            (= op ir_types.op-cmp-lt)
            (= op ir_types.op-cmp-eq))
          2]
        [else 1])]
    [extra : i32
      (if (!= (bit-and flags ir_types.flag-strength) 0)
        0
        (if (= ty 6)
          1
          0))]
    (+ base extra)))