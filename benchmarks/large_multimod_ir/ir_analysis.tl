;# benchmarks/large_multimod_ir/ir_analysis.tl - Shared CFG, dominator, liveness, use-def, and worklist analyses.
(module ir_analysis)

(import ir_types)
(import ir_access)
(import ir_buf)

(define (ir-record-operand-use!
  [isl : (&mut isl (Slice ir_types.IrInstr))]
  [vsl : (&mut vsl (Slice ir_types.IrVreg))]
  [op-id : i32]
  [in-loop? : bool]
  [ilen : i64]
  [vlen : i64]) : unit
  (when
    (and (>= op-id 0) (< (cast op-id : i64) ilen))
    (let
      [oi : i64 (cast op-id : i64)]
      [vr : i64 (cast (array-ref isl oi).vreg : i64)]
      (set! (array-ref isl oi).use-count (+ (array-ref isl oi).use-count 1))
      (when
        (and (>= vr 0) (< vr vlen))
        (set! (array-ref vsl vr).use-count (+ (array-ref vsl vr).use-count 1))
        (when
          in-loop?
          (set! (array-ref vsl vr).loop-uses (+ (array-ref vsl vr).loop-uses 1)))))))

(define (ir-recompute-uses! [m : (&mut m ir_buf.IrModule)]) : unit
  (let
    [ilen : i64 m.instrs.len]
    [vlen : i64 m.vregs.len]
    [blen : i64 m.blocks.len]
    [isl (ir_buf.ir-instr-view-mut (&mut m.instrs))]
    [vsl (ir_buf.ir-vreg-view-mut (&mut m.vregs))]
    [bsl (ir_buf.ir-block-view (& m.blocks))]
    [i : i64 0]
    (while (< i ilen)
      (set! (array-ref isl i).use-count 0)
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i vlen)
      (set! (array-ref vsl i).use-count 0)
      (set! (array-ref vsl i).loop-uses 0)
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i ilen)
      (let
        [fl : u32 (array-ref isl i).flags]
        (when
          (!= (bit-and fl ir_types.flag-live) 0)
          (let
            [bid : i64 (cast (array-ref isl i).block : i64)]
            [in-loop? : bool
              (and (>= bid 0) (< bid blen) (> (array-ref bsl bid).loop-depth 0))]
            [lhs : i32 (array-ref isl i).lhs]
            [rhs : i32 (array-ref isl i).rhs]
            (ir-record-operand-use! isl vsl lhs in-loop? ilen vlen)
            (ir-record-operand-use! isl vsl rhs in-loop? ilen vlen))))
      (set! i (+ i 1)))))

(define (ir-compute-dominators! [m : (&mut m ir_buf.IrModule)]) : unit
  (set! m.doms.len 0)
  (let
    [blen : i64 m.blocks.len]
    [i : i64 0]
    (while (< i blen)
      (let
        [dom : i64
          (cast (array-ref (ir_buf.ir-block-view (& m.blocks)) i).dom : i64)]
        [_idx : i64 (ir_buf.ir-i64-buf-push! (&mut m.doms) dom)]
        unit)
      (set! i (+ i 1)))
    (let
      [esl (ir_buf.ir-edge-view (& m.edges))]
      [dsl (ir_buf.ir-i64-view-mut (&mut m.doms))]
      [bsl (ir_buf.ir-block-view-mut (&mut m.blocks))]
      [pass : i64 0]
      (while (< pass 2)
        (let
          [ei : i64 0]
          (while (< ei m.edges.len)
            (let
              [e (& (array-ref esl ei))]
              (when
                (= e.backedge 0)
                (let
                  [src : i64 (cast e.src : i64)]
                  [dst : i64 (cast e.dst : i64)]
                  (when
                    (and (>= src 0) (< src blen) (>= dst 0) (< dst blen))
                    (let
                      [dsrc : i64 (array-ref dsl src)]
                      [ddst : i64 (array-ref dsl dst)]
                      (when
                        (< dsrc ddst)
                        (set! (array-ref dsl dst) dsrc)
                        (set! (array-ref bsl dst).dom (cast dsrc : i32))))))))
            (set! ei (+ ei 1))))
        (set! pass (+ pass 1))))))

(define (ir-recompute-liveness! [m : (&mut m ir_buf.IrModule)]) : unit
  (let
    [blen : i64 m.blocks.len]
    [ilen : i64 m.instrs.len]
    [isl (ir_buf.ir-instr-view (& m.instrs))]
    [bsl (ir_buf.ir-block-view-mut (&mut m.blocks))]
    [b : i64 0]
    (while (< b blen)
      (let
        [st : i64 (cast (array-ref bsl b).start-idx : i64)]
        [ln : i64 (cast (array-ref bsl b).len : i64)]
        [use-mask : u64 0]
        [def-mask : u64 0]
        [k : i64 0]
        (while (< k ln)
          (let
            [idx : i64 (+ st k)]
            (when
              (< idx ilen)
              (let
                [inst (& (array-ref isl idx))]
                (when
                  (!= (bit-and inst.flags ir_types.flag-live) 0)
                  (when
                    (>= inst.lhs 0)
                    (let
                      [bit : u64
                        (shl 1 (bit-and (cast (cast inst.lhs : i64) : u64) 63))]
                      (when
                        (= (bit-and def-mask bit) 0)
                        (set! use-mask (bit-or use-mask bit)))))
                  (when
                    (>= inst.rhs 0)
                    (let
                      [bit : u64
                        (shl 1 (bit-and (cast (cast inst.rhs : i64) : u64) 63))]
                      (when
                        (= (bit-and def-mask bit) 0)
                        (set! use-mask (bit-or use-mask bit)))))
                  (set!
                    def-mask
                    (bit-or
                      def-mask
                      (shl 1 (bit-and (cast (cast inst.vreg : i64) : u64) 63))))))))
          (set! k (+ k 1)))
        (set! (array-ref bsl b).live-in use-mask)
        (set! (array-ref bsl b).live-out def-mask))
      (set! b (+ b 1)))
    ;; Two reverse dataflow sweeps
    (let
      [sweep : i64 0]
      (while (< sweep 2)
        (let
          [rb : i64 (- blen 1)]
          (while (>= rb 0)
            (let
              [s0 : i64 (cast (array-ref bsl rb).succ0 : i64)]
              [s1 : i64 (cast (array-ref bsl rb).succ1 : i64)]
              [out-m : u64 (array-ref bsl rb).live-out]
              (when
                (and (>= s0 0) (< s0 blen))
                (set! out-m (bit-or out-m (array-ref bsl s0).live-in)))
              (when
                (and (>= s1 0) (< s1 blen))
                (set! out-m (bit-or out-m (array-ref bsl s1).live-in)))
              (set! (array-ref bsl rb).live-out out-m)
              (set!
                (array-ref bsl rb).live-in
                (bit-or (array-ref bsl rb).live-in (bit-and out-m 0xffffffff))))
            (set! rb (- rb 1))))
        (set! sweep (+ sweep 1))))))

(define (ir-worklist-seed! [m : (&mut m ir_buf.IrModule)] [salt : i64]) : unit
  (set! m.work.len 0)
  (let
    [ilen : i64 m.instrs.len]
    [blen : i64 m.blocks.len]
    [i : i64 0]
    (while (< i ilen)
      (let
        [isl (ir_buf.ir-instr-view (& m.instrs))]
        [bsl (ir_buf.ir-block-view (& m.blocks))]
        [inst (& (array-ref isl i))]
        (when
          (!= (bit-and inst.flags ir_types.flag-live) 0)
          (let
            [bid : i64 (cast inst.block : i64)]
            [cw : i64 (ir_access.ir-instr-cost-word inst)]
            [bm : u64
              (if (and (>= bid 0) (< bid blen))
                (ir_access.ir-block-metric-word (& (array-ref bsl bid)))
                0)]
            [prio : i32
              (cast
                (bit-and (+ cw (cast (bit-and bm 127) : i64) salt) 1023)
                : i32)]
            (when
              (>= (bit-and (cast prio : i64) 3) 1)
              (let
                [_wi : i64
                  (ir_buf.ir-work-buf-push!
                    (&mut m.work)
                    (ir_types.IrWorkItem
                      inst.id
                      inst.block
                      prio
                      (cast (bit-and salt 7) : i32)))]
                unit)))))
      (set! i (+ i 1)))))