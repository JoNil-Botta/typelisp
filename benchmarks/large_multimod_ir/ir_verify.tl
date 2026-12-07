;# benchmarks/large_multimod_ir/ir_verify.tl - Structural IR/MIR verifier, coverage gate, and FNV-1a checksum.
(module ir_verify)

(import ir_types)
(import ir_access)
(import ir_buf)
(import stdlib.io)

(define (verify-and-checksum!
  [m : (&mut m ir_buf.IrModule)]
  [expected-fn-mask : i64]
  [final-round? : bool]) : u64
  (when
    (or
      (<= m.types.len 0)
      (> m.types.len m.types.cap)
      (<= m.instrs.len 0)
      (> m.instrs.len m.instrs.cap)
      (<= m.blocks.len 0)
      (> m.blocks.len m.blocks.cap)
      (<= m.vregs.len 0)
      (> m.vregs.len m.vregs.cap)
      (<= m.mir.len 0)
      (> m.mir.len m.mir.cap)
      (> m.edges.len m.edges.cap)
      (> m.work.len m.work.cap))
    (io.panic "large_multimod_ir: buffer bounds invariant failed"))
  (when
    (or
      (<= m.types.grow-count 0)
      (<= m.instrs.grow-count 0)
      (<= m.blocks.grow-count 0)
      (<= m.vregs.grow-count 0)
      (<= m.mir.grow-count 0)
      (<= m.work.grow-count 0)
      (<= m.gvn.rehash-count 0))
    (io.panic "large_multimod_ir: cold-tail grow invariant failed"))
  (let
    [acc : u64 m.stats.checksum]
    [tlen : i64 m.types.len]
    [ilen : i64 m.instrs.len]
    [blen : i64 m.blocks.len]
    [vlen : i64 m.vregs.len]
    [elen : i64 m.edges.len]
    [mlen : i64 m.mir.len]
    [tsl (ir_buf.ir-type-view (& m.types))]
    [isl (ir_buf.ir-instr-view (& m.instrs))]
    [bsl (ir_buf.ir-block-view (& m.blocks))]
    [vsl (ir_buf.ir-vreg-view (& m.vregs))]
    [esl (ir_buf.ir-edge-view (& m.edges))]
    [msl (ir_buf.ir-mir-view (& m.mir))]
    [i : i64 0]
    (while (< i tlen)
      (let
        [td (& (array-ref tsl i))]
        (when
          (<= td.width-bits 0)
          (io.panic "large_multimod_ir: invalid type width"))
        (set! acc (ir_access.ir-fnv-mix acc (ir_access.ir-type-layout-word td))))
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i blen)
      (let
        [blk (& (array-ref bsl i))]
        (when
          (or
            (< blk.start-idx 0)
            (<= blk.len 0)
            (> (+ (cast blk.start-idx : i64) (cast blk.len : i64)) ilen)
            (< blk.dom 0)
            (>= (cast blk.dom : i64) blen)
            (< blk.succ0 -1)
            (>= (cast blk.succ0 : i64) blen)
            (< blk.succ1 -1)
            (>= (cast blk.succ1 : i64) blen))
          (io.panic "large_multimod_ir: block invariant failed"))
        (set!
          acc
          (ir_access.ir-fnv-mix acc (ir_access.ir-block-metric-word blk))))
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i ilen)
      (let
        [inst (& (array-ref isl i))]
        (when
          (or
            (< inst.block 0)
            (>= (cast inst.block : i64) blen)
            (< inst.ty 0)
            (>= (cast inst.ty : i64) tlen)
            (< inst.vreg 0)
            (>= (cast inst.vreg : i64) vlen)
            (< inst.lhs -1)
            (>= (cast inst.lhs : i64) ilen)
            (< inst.rhs -1)
            (>= (cast inst.rhs : i64) ilen)
            (and (!= inst.op ir_types.op-phi) (>= inst.lhs inst.id))
            (and (!= inst.op ir_types.op-phi) (>= inst.rhs inst.id)))
          (io.panic "large_multimod_ir: instr SSA invariant failed"))
        (set! acc (ir_access.ir-fnv-mix acc (ir_access.ir-instr-digest inst))))
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i vlen)
      (let
        [vr (& (array-ref vsl i))]
        (when
          (or (< vr.ty 0) (>= (cast vr.ty : i64) tlen))
          (io.panic "large_multimod_ir: vreg invariant failed"))
        (set!
          acc
          (ir_access.ir-fnv-mix
            acc
            (cast (ir_access.ir-vreg-priority-word vr) : u64)))
        (set!
          acc
          (ir_access.ir-fnv-mix acc (cast (cast vr.phys-reg : i64) : u64)))
        (set!
          acc
          (ir_access.ir-fnv-mix acc (cast (cast vr.spill-slot : i64) : u64))))
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i elen)
      (let
        [e (& (array-ref esl i))]
        (set!
          acc
          (ir_access.ir-fnv-mix acc (cast (ir_access.ir-edge-priority e) : u64))))
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i mlen)
      (let
        [mop (& (array-ref msl i))]
        (when
          (or
            (< mop.block 0)
            (>= (cast mop.block : i64) blen)
            (<= mop.latency 0))
          (io.panic "large_multimod_ir: mir invariant failed"))
        (set! acc (ir_access.ir-fnv-mix acc (ir_access.ir-mir-encode-word mop))))
      (set! i (+ i 1)))
    ;; Verify 100% of instantiated stage modules and every function within them executed
    (when
      final-round?
      (let
        [hsl (ir_buf.ir-i64-view (& m.stage-hits))]
        [fsl (ir_buf.ir-i64-view (& m.stage-fn-masks))]
        [s : i64 0]
        (while (< s ir_types.ir-stage-count)
          (when
            (or
              (<= (array-ref hsl s) 0)
              (!= (array-ref fsl s) expected-fn-mask))
            (io.panic "large_multimod_ir: dead stage or function detected"))
          (set! acc (ir_access.ir-fnv-mix acc (cast (array-ref hsl s) : u64)))
          (set! acc (ir_access.ir-fnv-mix acc (cast (array-ref fsl s) : u64)))
          (set! s (+ s 1)))))
    (set! m.stats.verify-passes (+ m.stats.verify-passes 1))
    (set!
      m.stats.grow-events
      (+
        m.types.grow-count
        (+
          m.instrs.grow-count
          (+
            m.blocks.grow-count
            (+
              m.vregs.grow-count
              (+
                m.edges.grow-count
                (+ m.mir.grow-count (+ m.work.grow-count m.doms.grow-count))))))))
    (set! m.stats.rehash-events m.gvn.rehash-count)
    (set! acc (ir_access.ir-fnv-mix acc (cast m.stats.instrs-emitted : u64)))
    (set! acc (ir_access.ir-fnv-mix acc (cast m.stats.instrs-folded : u64)))
    (set! acc (ir_access.ir-fnv-mix acc (cast m.stats.instrs-cse : u64)))
    (set! acc (ir_access.ir-fnv-mix acc (cast m.stats.instrs-dce : u64)))
    (set! acc (ir_access.ir-fnv-mix acc (cast m.stats.instrs-licm : u64)))
    (set! acc (ir_access.ir-fnv-mix acc (cast m.stats.instrs-strength : u64)))
    (set! acc (ir_access.ir-fnv-mix acc (cast m.stats.instrs-peephole : u64)))
    (set! acc (ir_access.ir-fnv-mix acc (cast m.stats.mir-emitted : u64)))
    (set! acc (ir_access.ir-fnv-mix acc (cast m.stats.spills : u64)))
    (set! acc (ir_access.ir-fnv-mix acc (cast m.stats.coalesces : u64)))
    (set! acc (ir_access.ir-fnv-mix acc (cast m.stats.grow-events : u64)))
    (set! acc (ir_access.ir-fnv-mix acc (cast m.stats.rehash-events : u64)))
    (set! acc (ir_access.ir-fnv-mix acc (cast m.stats.stage-calls : u64)))
    (set! m.stats.checksum acc)
    acc))