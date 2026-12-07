;# benchmarks/large_multimod_ir/ir_tmpl_gvn.tl - GVN/CSE & worklist simplification stage macro.
(module ir_tmpl_gvn)

(import stdlib.comptime)

(defmacro (make-gvn-stage
  [tag : Expr]
  [stage-id : Expr]
  [local-idx : Expr]
  [salt : Expr]) : Module
  (let
    [tag-str : String
      (match tag
        [(Expr.Var s) s]
        [_ (comptime.comptime-error "ir_tmpl_gvn: expected tag identifier")])]
    [mod-name : Expr
      (comptime.expr-var
        (comptime.string-append "large_multimod_ir.gvn." tag-str))]
    `(begin
      (module ,mod-name)
      (import ir_types)
      (import ir_access)
      (import ir_buf)
      (define (leaf-a [gk : u64] [dom : i64] [op : i64]) : i64
        (let
          [a : i64 (bit-xor (cast (bit-and gk 4095) : i64) (+ ,salt dom))]
          [b : i64 (+ (* (bit-and a 2047) 17) (shl (bit-and op 15) 3))]
          [c : i64 (bit-xor b (+ ,stage-id ,local-idx))]
          [d : i64
            (+ (* (bit-and c 2047) 13) (cast (bit-and (shr gk 12) 511) : i64))]
          [e : i64 (bit-xor d (bit-and dom 255))]
          (+ (bit-and e 65535) (bit-and a 255))))
      (define (leaf-b [id : i64] [hit : i64] [uses : i64]) : i64
        (let
          [x : i64 (bit-xor (+ id ,salt) (+ hit ,local-idx))]
          [y : i64 (+ (* (bit-and x 2047) 29) (bit-and uses 255))]
          [z : i64 (bit-xor y (shl (bit-and hit 31) 4))]
          [w : i64 (+ (* (bit-and z 2047) 19) (bit-and id 255))]
          [r : i64 (bit-xor w (+ ,stage-id (bit-and uses 63)))]
          (+ (bit-and r 65535) (bit-and y 127))))
      (define (leaf-c [lhs : i64] [rhs : i64] [cw : i64]) : i64
        (let
          [p : i64 (+ (* (bit-and lhs 255) 11) (* (bit-and rhs 255) 13))]
          [q : i64 (bit-xor (+ p ,salt) (bit-and cw 1023))]
          [r : i64 (+ (* (bit-and q 2047) 7) ,stage-id)]
          [s : i64 (bit-xor r (+ ,local-idx (shl (bit-and lhs 31) 3)))]
          [t : i64 (+ (* (bit-and s 2047) 17) (bit-and rhs 255))]
          (+ (bit-and t 65535) (bit-and p 63))))
      (define (leaf-d [bid : i64] [len : i64] [depth : i64]) : i64
        (let
          [d : i64 (bit-xor (+ bid ,salt) (shl (bit-and depth 15) 4))]
          [e : i64 (+ (* (bit-and d 2047) 19) (bit-and len 255))]
          [f : i64 (bit-xor e (+ ,local-idx ,stage-id))]
          [g : i64 (+ (* (bit-and f 2047) 23) (bit-and bid 511))]
          [h : i64 (bit-xor g (shl (bit-and len 31) 2))]
          (+ (bit-and h 65535) (bit-and d 127))))
      (define (leaf-e [prio : i64] [reason : i64] [fl : i64]) : i64
        (let
          [u : i64 (bit-xor (+ prio ,salt) (* (bit-and reason 15) 9))]
          [v : i64 (+ (* (bit-and u 2047) 23) (bit-and fl 127))]
          [w : i64 (bit-xor v (shl (bit-and reason 7) 5))]
          [x : i64 (+ (* (bit-and w 2047) 13) ,stage-id)]
          [y : i64 (bit-xor x (+ ,local-idx (bit-and prio 255)))]
          (+ (bit-and y 65535) (bit-and v 255))))
      (define (leaf-f [key-lo : i64] [ep : i64] [hits : i64]) : i64
        (let
          [s : i64 (bit-xor (+ key-lo ,salt) (+ ep ,local-idx))]
          [t : i64 (+ (* (bit-and s 2047) 31) (bit-and hits 255))]
          [u : i64 (bit-xor t (+ ,stage-id (shl (bit-and ep 15) 3)))]
          [v : i64 (+ (* (bit-and u 2047) 11) (bit-and key-lo 511))]
          [w : i64 (bit-xor v (bit-and hits 127))]
          (+ (bit-and w 65535) (bit-and s 255))))
      (define (leaf-g [gk : u64] [bmw : u64] [cw : i64]) : i64
        (let
          [a : i64
            (bit-xor (cast (bit-and gk 4095) : i64) (+ ,salt (bit-and cw 511)))]
          [b : i64 (+ (* (bit-and a 2047) 17) (cast (bit-and bmw 1023) : i64))]
          [c : i64 (bit-xor b (+ ,stage-id ,local-idx))]
          [d : i64
            (+ (* (bit-and c 2047) 29) (cast (bit-and (shr gk 16) 511) : i64))]
          [e : i64 (bit-xor d (cast (bit-and (shr bmw 8) 255) : i64))]
          (+ (bit-and e 65535) (bit-and c 255))))
      (define (leaf-h [dig : u64] [tlw : u64] [idx : i64]) : i64
        (let
          [a : i64 (bit-xor (cast (bit-and dig 4095) : i64) (+ ,salt idx))]
          [b : i64 (+ (* (bit-and a 2047) 23) (cast (bit-and tlw 1023) : i64))]
          [c : i64 (bit-xor b (cast (bit-and (shr dig 13) 1023) : i64))]
          [d : i64 (+ (* (bit-and c 2047) 19) ,stage-id)]
          [e : i64 (bit-xor d (+ ,local-idx (bit-and idx 255)))]
          (+ (bit-and e 65535) (bit-and d 127))))
      (define (post-a [sum : i64] [glen : i64] [h : u64]) : u64
        (let
          [x : u64 (bit-xor h (cast (+ sum ,salt) : u64))]
          [y : u64 (* (bit-xor x (shl (cast glen : u64) 8)) 0x9e3779b97f4a7c15)]
          [z : u64 (bit-xor y (shr y 29))]
          [w : u64
            (* (bit-xor z (cast (+ ,stage-id 53) : u64)) 0x517cc1b727220a95)]
          (bit-xor w (shr w 31))))
      (define (post-b [sum : i64] [wlen : i64] [h : u64]) : u64
        (let
          [x : u64 (bit-xor h (cast (+ sum ,local-idx) : u64))]
          [y : u64
            (* (bit-xor x (shl (cast wlen : u64) 10)) 0xbf58476d1ce4e5b9)]
          [z : u64 (bit-xor y (shr y 27))]
          [w : u64 (* (bit-xor z (cast (+ ,salt 71) : u64)) 0x94d049bb133111eb)]
          (bit-xor w (shr w 29))))
      ;; Acyclic GVN probe/insert & dominated CSE handler
      (define (dispatch-a!
        [m : (&mut m ir_buf.IrModule)]
        [idx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 256))
        (let
          [isl (ir_buf.ir-instr-view-mut (&mut m.instrs))]
          [bsl (ir_buf.ir-block-view (& m.blocks))]
          [op : i32 (array-ref isl idx).op]
          [fl : u32 (array-ref isl idx).flags]
          [id : i32 (array-ref isl idx).id]
          [blk-id : i32 (array-ref isl idx).block]
          [uses : i32 (array-ref isl idx).use-count]
          [pure? : bool (ir_access.ir-op-is-pure? op fl)]
          [gk : u64 (ir_access.ir-instr-gvn-key (& (array-ref isl idx)))]
          [cw : i64 (ir_access.ir-instr-cost-word (& (array-ref isl idx)))]
          [dom : i32 (array-ref bsl (cast blk-id : i64)).dom]
          (when
            pure?
            (let
              [skey : u64 (bit-xor gk (cast (bit-and ,local-idx 3) : u64))]
              [hit : i32 (ir_buf.ir-gvn-insert! (&mut m.gvn) skey id)]
              (when
                (and (!= hit id) (>= hit 0) (< hit id))
                (let
                  [hblk : i32 (array-ref isl (cast hit : i64)).block]
                  (when
                    (or (= hblk blk-id) (= hblk dom))
                    (set!
                      (array-ref isl idx).flags
                      (bit-or (array-ref isl idx).flags ir_types.flag-cse))
                    (set!
                      (array-ref isl idx).stage-mark
                      (cast (+ ,stage-id 100) : i32))
                    (set! m.stats.instrs-cse (+ m.stats.instrs-cse 1)))))
              (let
                [v : i64
                  (+
                    (leaf-a gk (cast dom : i64) (cast op : i64))
                    (leaf-b (cast id : i64) (cast hit : i64) (cast uses : i64)))]
                (set!
                  acc.hash
                  (ir_access.ir-fnv-mix acc.hash (bit-xor skey (cast v : u64))))
                (set! acc.work (+ acc.work (bit-and v 63))))))
          (unless
            pure?
            (set!
              acc.hash
              (ir_access.ir-fnv-mix acc.hash (bit-xor gk (cast cw : u64)))))))
      ;; Acyclic operand-forwarding / copy-prop handler
      (define (dispatch-b!
        [m : (&mut m ir_buf.IrModule)]
        [idx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 512))
        (let
          [isl (ir_buf.ir-instr-view-mut (&mut m.instrs))]
          [cw : i64 (ir_access.ir-instr-cost-word (& (array-ref isl idx)))]
          [dig : u64 (ir_access.ir-instr-digest (& (array-ref isl idx)))]
          [id : i32 (array-ref isl idx).id]
          [lhs : i32 (array-ref isl idx).lhs]
          (when
            (>= lhs 0)
            (let
              [li-fl : u32 (array-ref isl (cast lhs : i64)).flags]
              [li-lhs : i32 (array-ref isl (cast lhs : i64)).lhs]
              (when
                (and
                  (!= (bit-and li-fl ir_types.flag-cse) 0)
                  (>= li-lhs 0)
                  (< li-lhs id))
                (set! (array-ref isl idx).lhs li-lhs)
                (set! m.stats.instrs-peephole (+ m.stats.instrs-peephole 1)))))
          (let
            [v : i64
              (leaf-c
                (cast (array-ref isl idx).lhs : i64)
                (cast (array-ref isl idx).rhs : i64)
                cw)]
            (set!
              acc.hash
              (ir_access.ir-fnv-mix acc.hash (bit-xor dig (cast v : u64))))
            (set! acc.work (+ acc.work (bit-and v 63))))))
      ;; Acyclic block GVN-density analyzer
      (define (dispatch-c!
        [m : (&mut m ir_buf.IrModule)]
        [bidx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 1024))
        (let
          [bsl (ir_buf.ir-block-view (& m.blocks))]
          [blk (& (array-ref bsl bidx))]
          [bmw : u64 (ir_access.ir-block-metric-word blk)]
          [v : i64
            (leaf-d
              (cast blk.id : i64)
              (cast blk.len : i64)
              (cast blk.loop-depth : i64))]
          (set!
            acc.hash
            (ir_access.ir-fnv-mix acc.hash (bit-xor bmw (cast v : u64))))
          (set! acc.work (+ acc.work (bit-and v 31)))
          (when
            (and
              (< m.work.len (* m.instrs.len 2))
              (< (cast blk.start-idx : i64) m.instrs.len))
            (let
              [wi : ir_types.IrWorkItem
                (ir_types.IrWorkItem
                  blk.start-idx
                  blk.id
                  (cast (bit-and v 511) : i32)
                  3)]
              [_p : i64 (ir_buf.ir-work-buf-push! (&mut m.work) wi)]
              unit))))
      ;; Acyclic worklist prioritization & GVN recheck handler
      (define (dispatch-d!
        [m : (&mut m ir_buf.IrModule)]
        [widx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 2048))
        (let
          [wsl (ir_buf.ir-work-view (& m.work))]
          [isl (ir_buf.ir-instr-view (& m.instrs))]
          [wi (& (array-ref wsl widx))]
          [iid : i64 (cast wi.instr-id : i64)]
          (when
            (and (>= iid 0) (< iid m.instrs.len))
            (let
              [inst (& (array-ref isl iid))]
              [gk : u64 (ir_access.ir-instr-gvn-key inst)]
              [v : i64
                (+
                  (leaf-e
                    (cast wi.priority : i64)
                    (cast wi.reason : i64)
                    (cast inst.flags : i64))
                  (leaf-f
                    (cast (bit-and gk 2047) : i64)
                    (cast m.gvn.epoch : i64)
                    (cast inst.use-count : i64)))]
              (set!
                acc.hash
                (ir_access.ir-fnv-mix acc.hash (bit-xor gk (cast v : u64))))
              (set! acc.work (+ acc.work (bit-and v 63)))))))
      ;; Acyclic GVN congruence & dominance verification handler
      (define (dispatch-e!
        [m : (&mut m ir_buf.IrModule)]
        [idx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 262144))
        (let
          [ilen : i64 m.instrs.len]
          [isl (ir_buf.ir-instr-view (& m.instrs))]
          [bsl (ir_buf.ir-block-view (& m.blocks))]
          [tsl (ir_buf.ir-type-view (& m.types))]
          [vsl (ir_buf.ir-vreg-view (& m.vregs))]
          [inst (& (array-ref isl idx))]
          [blk (& (array-ref bsl (cast inst.block : i64)))]
          [td (& (array-ref tsl (cast inst.ty : i64)))]
          [vr (& (array-ref vsl (cast inst.vreg : i64)))]
          [gk : u64 (ir_access.ir-instr-gvn-key inst)]
          [cw : i64 (ir_access.ir-instr-cost-word inst)]
          [dig : u64 (ir_access.ir-instr-digest inst)]
          [bmw : u64 (ir_access.ir-block-metric-word blk)]
          [tlw : u64 (ir_access.ir-type-layout-word td)]
          [pw : i64 (ir_access.ir-vreg-priority-word vr)]
          [pair : i64 (ir_access.ir-canon-pair inst.op inst.lhs inst.rhs)]
          [comm? : bool (ir_access.ir-op-is-commutative? inst.op)]
          [g0 : i64 (leaf-g gk bmw (+ cw pw))]
          [h0 : i64 (leaf-h dig tlw idx)]
          [comb : u64
            (bit-xor
              (bit-xor gk dig)
              (bit-xor
                bmw
                (bit-xor
                  tlw
                  (bit-xor
                    (cast pair : u64)
                    (cast
                      (+
                        g0
                        (+
                          h0
                          (if comm?
                            11
                            3)))
                      : u64)))))]
          (set! acc.hash (ir_access.ir-fnv-mix acc.hash comb))
          (set! acc.work (+ acc.work (bit-and (+ g0 h0) 63)))
          (when
            (and
              (< m.work.len (* ilen 2))
              (= (bit-and (+ idx ,local-idx) 31) 2))
            (let
              [wi : ir_types.IrWorkItem
                (ir_types.IrWorkItem
                  inst.id
                  inst.block
                  (cast (bit-and (+ g0 h0) 1023) : i32)
                  3)]
              [_p : i64 (ir_buf.ir-work-buf-push! (&mut m.work) wi)]
              unit))))
      (define (sweep-a!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 4096))
        (let
          [ilen : i64 m.instrs.len]
          [sum : i64 0]
          [i : i64 ,local-idx]
          (while (< i ilen)
            (let
              [isl (ir_buf.ir-instr-view (& m.instrs))]
              [bsl (ir_buf.ir-block-view (& m.blocks))]
              [tsl (ir_buf.ir-type-view (& m.types))]
              [inst (& (array-ref isl i))]
              [gk : u64 (ir_access.ir-instr-gvn-key inst)]
              [cw : i64 (ir_access.ir-instr-cost-word inst)]
              [dig : u64 (ir_access.ir-instr-digest inst)]
              [bmw : u64
                (ir_access.ir-block-metric-word
                  (& (array-ref bsl (cast inst.block : i64))))]
              [tlw : u64
                (ir_access.ir-type-layout-word
                  (& (array-ref tsl (cast inst.ty : i64))))]
              [s0 : i64
                (leaf-a gk (cast inst.block : i64) (cast inst.op : i64))]
              [s1 : i64
                (leaf-b
                  (cast inst.id : i64)
                  (cast inst.lhs : i64)
                  (cast inst.use-count : i64))]
              [s2 : i64 (leaf-c (cast inst.lhs : i64) (cast inst.rhs : i64) cw)]
              [s3 : i64
                (leaf-d (cast inst.block : i64) (cast inst.cost : i64) 1)]
              [s4 : i64 (leaf-e (+ s0 s1) 3 (cast inst.flags : i64))]
              [s5 : i64
                (leaf-f
                  (+ s2 s3)
                  (cast m.gvn.epoch : i64)
                  (cast inst.use-count : i64))]
              [s6 : i64 (leaf-g gk bmw cw)]
              [s7 : i64 (leaf-h dig tlw i)]
              (set! acc.mask (bit-or acc.mask 196671))
              (set! sum (+ sum (bit-and (+ s4 (+ s5 (+ s6 s7))) 255))))
            (dispatch-a! m i acc)
            (dispatch-b! m i acc)
            (set! i (+ i 30)))
          (when
            (> ilen 0)
            (set! acc.mask (bit-or acc.mask 64))
            (set! acc.hash (post-a sum m.gvn.len acc.hash)))))
      (define (sweep-b!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 8192))
        (let
          [blen : i64 m.blocks.len]
          [wlen : i64 m.work.len]
          [sum : i64 0]
          [b : i64
            (if (< ,local-idx blen)
              ,local-idx
              0)]
          (while (< b blen)
            (dispatch-c! m b acc)
            (set! sum (+ sum 1))
            (set! b (+ b 30)))
          (let
            [w : i64
              (if (< ,local-idx wlen)
                ,local-idx
                0)]
            (while (< w wlen)
              (dispatch-d! m w acc)
              (set! w (+ w 30))))
          (when
            (> blen 0)
            (set! acc.mask (bit-or acc.mask 128))
            (set! acc.hash (post-b sum wlen acc.hash)))))
      (define (sweep-c!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 16384))
        (let
          [ilen : i64 m.instrs.len]
          [isl (ir_buf.ir-instr-view (& m.instrs))]
          [i : i64
            (if (< ,local-idx ilen)
              ,local-idx
              0)]
          (while (< i ilen)
            (let
              [inst (& (array-ref isl i))]
              [dig : u64 (ir_access.ir-instr-digest inst)]
              [gk : u64 (ir_access.ir-instr-gvn-key inst)]
              (set! acc.hash (ir_access.ir-fnv-mix acc.hash (bit-xor dig gk)))
              (set! acc.work (+ acc.work (cast (bit-and gk 15) : i64))))
            (set! i (+ i 30)))))
      (define (sweep-d!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 524288))
        (let
          [ilen : i64 m.instrs.len]
          [elen : i64 m.edges.len]
          [i : i64 ,local-idx]
          (while (< i ilen)
            (dispatch-e! m i acc)
            (set! i (+ i 30)))
          (let
            [esl (ir_buf.ir-edge-view (& m.edges))]
            [e : i64
              (if (< ,local-idx elen)
                ,local-idx
                0)]
            (while (< e elen)
              (let
                [ed (& (array-ref esl e))]
                [ep : i64 (ir_access.ir-edge-priority ed)]
                [sc : i64
                  (leaf-g
                    (cast ep : u64)
                    (cast (cast ed.src : i64) : u64)
                    (cast ed.weight : i64))]
                (set!
                  acc.hash
                  (ir_access.ir-fnv-mix
                    acc.hash
                    (bit-xor (cast ep : u64) (cast sc : u64))))
                (set! acc.work (+ acc.work (bit-and sc 31))))
              (set! e (+ e 30))))))
      (define (run-stage! [m : (&mut m ir_buf.IrModule)]) : unit
        (let
          [acc : ir_types.StageAcc
            (ir_types.StageAcc
              (bit-xor m.stats.checksum (cast ,salt : u64))
              0
              0)]
          (sweep-a! m (&mut acc))
          (sweep-b! m (&mut acc))
          (sweep-c! m (&mut acc))
          (sweep-d! m (&mut acc))
          (set! acc.mask (bit-or acc.mask 32768))
          (ir_buf.ir-record-stage-exec! m ,stage-id acc.mask)
          (set!
            m.stats.checksum
            (ir_access.ir-fnv-mix
              m.stats.checksum
              (bit-xor acc.hash (cast acc.work : u64)))))))))