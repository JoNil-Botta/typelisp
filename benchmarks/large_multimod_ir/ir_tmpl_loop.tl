;# benchmarks/large_multimod_ir/ir_tmpl_loop.tl - Loop analysis, LICM & IV strength-rewrite stage macro.
(module ir_tmpl_loop)

(import stdlib.comptime)

(defmacro (make-loop-stage
  [tag : Expr]
  [stage-id : Expr]
  [local-idx : Expr]
  [salt : Expr]) : Module
  (let
    [tag-str : String
      (match tag
        [(Expr.Var s) s]
        [_ (comptime.comptime-error "ir_tmpl_loop: expected tag identifier")])]
    [mod-name : Expr
      (comptime.expr-var
        (comptime.string-append "large_multimod_ir.loop." tag-str))]
    `(begin
      (module ,mod-name)
      (import ir_types)
      (import ir_access)
      (import ir_buf)
      (define (leaf-a [depth : i64] [wt : i64] [len : i64]) : i64
        (let
          [a : i64
            (bit-xor (+ depth ,salt) (+ (bit-and wt 1023) (bit-and len 255)))]
          [b : i64 (+ (* (bit-and a 2047) 17) (shl (bit-and depth 15) 4))]
          [c : i64 (bit-xor b (+ ,stage-id ,local-idx))]
          [d : i64 (+ (* (bit-and c 2047) 13) (bit-and wt 511))]
          [e : i64 (bit-xor d (shl (bit-and len 31) 3))]
          (+ (bit-and e 65535) (bit-and a 255))))
      (define (leaf-b [start : i64] [lhs : i64] [rhs : i64]) : i64
        (let
          [x : i64
            (bit-xor (+ start ,salt) (+ (bit-and lhs 511) (bit-and rhs 511)))]
          [y : i64 (+ (* (bit-and x 2047) 29) (bit-and start 255))]
          [z : i64 (bit-xor y (shl (bit-and start 31) 3))]
          [w : i64 (+ (* (bit-and z 2047) 19) ,stage-id)]
          [r : i64 (bit-xor w (+ ,local-idx (bit-and lhs 127)))]
          (+ (bit-and r 65535) (bit-and y 127))))
      (define (leaf-c [op : i64] [aux : i64] [sc : i64]) : i64
        (let
          [p : i64 (+ (* (bit-and op 31) 13) (* (bit-and sc 127) 11))]
          [q : i64 (bit-xor (+ p ,salt) (bit-and aux 1023))]
          [r : i64 (+ (* (bit-and q 2047) 19) ,stage-id)]
          [s : i64 (bit-xor r (+ ,local-idx (shl (bit-and op 15) 4)))]
          [t : i64 (+ (* (bit-and s 2047) 7) (bit-and sc 255))]
          (+ (bit-and t 65535) (bit-and p 63))))
      (define (leaf-d [src : i64] [dst : i64] [be : i64]) : i64
        (let
          [d : i64 (bit-xor (+ src ,salt) (+ dst ,local-idx))]
          [e : i64 (+ (* (bit-and d 2047) 23) (shl (bit-and be 7) 5))]
          [f : i64 (bit-xor e (+ ,stage-id (bit-and src 63)))]
          [g : i64 (+ (* (bit-and f 2047) 17) (bit-and dst 255))]
          [h : i64 (bit-xor g (shl (bit-and be 3) 6))]
          (+ (bit-and h 65535) (bit-and d 127))))
      (define (leaf-e [lu : i64] [u : i64] [rc : i64]) : i64
        (let
          [u0 : i64 (bit-xor (+ lu ,salt) (+ u ,local-idx))]
          [v0 : i64 (+ (* (bit-and u0 2047) 15) (* (bit-and rc 15) 9))]
          [w0 : i64 (bit-xor v0 (shl (bit-and rc 7) 4))]
          [x0 : i64 (+ (* (bit-and w0 2047) 13) ,stage-id)]
          [y0 : i64 (bit-xor x0 (bit-and lu 255))]
          (+ (bit-and y0 65535) (bit-and u0 255))))
      (define (leaf-f [dom : i64] [pred : i64] [cw : i64]) : i64
        (let
          [s : i64 (bit-xor (+ dom ,salt) (+ pred ,local-idx))]
          [t : i64 (+ (* (bit-and s 2047) 31) (bit-and cw 1023))]
          [u : i64 (bit-xor t (+ ,stage-id (shl (bit-and pred 15) 3)))]
          [v : i64 (+ (* (bit-and u 2047) 11) (bit-and dom 511))]
          [w : i64 (bit-xor v (bit-and cw 127))]
          (+ (bit-and w 65535) (bit-and t 127))))
      (define (leaf-g [bmw : u64] [pw : i64] [depth : i64]) : i64
        (let
          [a : i64
            (bit-xor (cast (bit-and bmw 4095) : i64) (+ ,salt (bit-and pw 511)))]
          [b : i64 (+ (* (bit-and a 2047) 27) (shl (bit-and depth 15) 3))]
          [c : i64 (bit-xor b (+ ,stage-id ,local-idx))]
          [d : i64
            (+ (* (bit-and c 2047) 19) (cast (bit-and (shr bmw 14) 511) : i64))]
          [e : i64 (bit-xor d (bit-and pw 255))]
          (+ (bit-and e 65535) (bit-and c 255))))
      (define (leaf-h [dig : u64] [gk : u64] [idx : i64]) : i64
        (let
          [a : i64 (bit-xor (cast (bit-and dig 4095) : i64) (+ ,salt idx))]
          [b : i64 (+ (* (bit-and a 2047) 17) (cast (bit-and gk 1023) : i64))]
          [c : i64 (bit-xor b (cast (bit-and (shr dig 9) 1023) : i64))]
          [d : i64 (+ (* (bit-and c 2047) 23) ,stage-id)]
          [e : i64 (bit-xor d (+ ,local-idx (bit-and idx 255)))]
          (+ (bit-and e 65535) (bit-and d 127))))
      (define (post-a [hoisted : i64] [blen : i64] [h : u64]) : u64
        (let
          [x : u64 (bit-xor h (cast (+ hoisted ,salt) : u64))]
          [y : u64 (* (bit-xor x (shl (cast blen : u64) 8)) 0x94d049bb133111eb)]
          [z : u64 (bit-xor y (shr y 29))]
          [w : u64
            (* (bit-xor z (cast (+ ,stage-id 89) : u64)) 0x9e3779b97f4a7c15)]
          (bit-xor w (shr w 31))))
      (define (post-b [edges : i64] [vlen : i64] [h : u64]) : u64
        (let
          [x : u64 (bit-xor h (cast (+ edges ,local-idx) : u64))]
          [y : u64 (* (bit-xor x (shl (cast vlen : u64) 7)) 0x517cc1b727220a95)]
          [z : u64 (bit-xor y (shr y 27))]
          [w : u64 (* (bit-xor z (cast (+ ,salt 97) : u64)) 0xbf58476d1ce4e5b9)]
          (bit-xor w (shr w 29))))
      ;; Acyclic LICM candidate evaluator & hoister
      (define (dispatch-a!
        [m : (&mut m ir_buf.IrModule)]
        [idx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 256))
        (let
          [ilen : i64 m.instrs.len]
          [isl (ir_buf.ir-instr-view-mut (&mut m.instrs))]
          [bsl (ir_buf.ir-block-view (& m.blocks))]
          [inst (&mut (array-ref isl idx))]
          [blk (& (array-ref bsl (cast inst.block : i64)))]
          [hoist? : bool (ir_access.ir-instr-can-hoist? inst blk)]
          [cw : i64 (ir_access.ir-instr-cost-word inst)]
          [bmw : u64 (ir_access.ir-block-metric-word blk)]
          (when
            hoist?
            (set! inst.flags (bit-or inst.flags ir_types.flag-hoisted))
            (when (> inst.cost 1) (set! inst.cost (- inst.cost 1)))
            (set! m.stats.instrs-licm (+ m.stats.instrs-licm 1)))
          (let
            [v : i64
              (+
                (leaf-a
                  (cast blk.loop-depth : i64)
                  (cast blk.exec-weight : i64)
                  (cast blk.len : i64))
                (leaf-b
                  (cast blk.start-idx : i64)
                  (cast inst.lhs : i64)
                  (cast inst.rhs : i64)))]
            (set!
              acc.hash
              (ir_access.ir-fnv-mix
                acc.hash
                (bit-xor bmw (bit-xor (cast cw : u64) (cast v : u64)))))
            (set! acc.work (+ acc.work (bit-and v 63))))
          (when
            (and hoist? (< m.work.len (* ilen 2)))
            (let
              [wi : ir_types.IrWorkItem
                (ir_types.IrWorkItem
                  inst.id
                  inst.block
                  (cast (bit-and cw 511) : i32)
                  4)]
              [_p : i64 (ir_buf.ir-work-buf-push! (&mut m.work) wi)]
              unit))))
      ;; Acyclic induction-variable & loop strength analyzer
      (define (dispatch-b!
        [m : (&mut m ir_buf.IrModule)]
        [idx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 512))
        (let
          [isl (ir_buf.ir-instr-view-mut (&mut m.instrs))]
          [bsl (ir_buf.ir-block-view (& m.blocks))]
          [inst (&mut (array-ref isl idx))]
          [blk (& (array-ref bsl (cast inst.block : i64)))]
          [sc : i32
            (ir_access.ir-strength-score inst.op inst.aux blk.loop-depth)]
          [dig : u64 (ir_access.ir-instr-digest inst)]
          (when
            (and (> blk.loop-depth 0) (= inst.op ir_types.op-add) (>= sc 4))
            (set! inst.stage-mark (cast (+ ,stage-id 200) : i32))
            (set! m.stats.instrs-strength (+ m.stats.instrs-strength 1)))
          (let
            [v : i64
              (+
                (leaf-c (cast inst.op : i64) inst.aux (cast sc : i64))
                (leaf-f
                  (cast blk.dom : i64)
                  (cast blk.pred-count : i64)
                  (cast sc : i64)))]
            (set!
              acc.hash
              (ir_access.ir-fnv-mix acc.hash (bit-xor dig (cast v : u64))))
            (set! acc.work (+ acc.work (bit-and v 63))))))
      ;; Acyclic backedge & loop-weight updater
      (define (dispatch-c!
        [m : (&mut m ir_buf.IrModule)]
        [eidx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 1024))
        (let
          [blen : i64 m.blocks.len]
          [esl (ir_buf.ir-edge-view-mut (&mut m.edges))]
          [bsl (ir_buf.ir-block-view-mut (&mut m.blocks))]
          [e (&mut (array-ref esl eidx))]
          [ep : i64 (ir_access.ir-edge-priority e)]
          [v : i64
            (leaf-d
              (cast e.src : i64)
              (cast e.dst : i64)
              (cast e.backedge : i64))]
          (when
            (and (= e.backedge 1) (>= e.dst 0) (< (cast e.dst : i64) blen))
            (let
              [hdr (&mut (array-ref bsl (cast e.dst : i64)))]
              (set! hdr.exec-weight (+ hdr.exec-weight 1))))
          (set!
            acc.hash
            (ir_access.ir-fnv-mix
              acc.hash
              (bit-xor (cast ep : u64) (cast v : u64))))
          (set! acc.work (+ acc.work (bit-and v 31)))))
      ;; Acyclic loop-vreg pressure scorer
      (define (dispatch-d!
        [m : (&mut m ir_buf.IrModule)]
        [vidx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 2048))
        (let
          [vsl (ir_buf.ir-vreg-view-mut (&mut m.vregs))]
          [vr (&mut (array-ref vsl vidx))]
          [pw : i64 (ir_access.ir-vreg-priority-word vr)]
          [v : i64
            (leaf-e
              (cast vr.loop-uses : i64)
              (cast vr.use-count : i64)
              (cast vr.reg-class : i64))]
          (when
            (> vr.loop-uses 0)
            (set! vr.hint (cast (bit-and (+ (cast vr.hint : i64) v) 15) : i32)))
          (set!
            acc.hash
            (ir_access.ir-fnv-mix
              acc.hash
              (bit-xor (cast pw : u64) (cast v : u64))))
          (set! acc.work (+ acc.work (bit-and v 31)))))
      ;; Acyclic loop-nest invariant & cost-model verifier
      (define (dispatch-e!
        [m : (&mut m ir_buf.IrModule)]
        [idx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 262144))
        (let
          [ilen : i64 m.instrs.len]
          [isl (ir_buf.ir-instr-view (& m.instrs))]
          [bsl (ir_buf.ir-block-view (& m.blocks))]
          [vsl (ir_buf.ir-vreg-view (& m.vregs))]
          [tsl (ir_buf.ir-type-view (& m.types))]
          [inst (& (array-ref isl idx))]
          [blk (& (array-ref bsl (cast inst.block : i64)))]
          [vr (& (array-ref vsl (cast inst.vreg : i64)))]
          [td (& (array-ref tsl (cast inst.ty : i64)))]
          [gk : u64 (ir_access.ir-instr-gvn-key inst)]
          [cw : i64 (ir_access.ir-instr-cost-word inst)]
          [dig : u64 (ir_access.ir-instr-digest inst)]
          [bmw : u64 (ir_access.ir-block-metric-word blk)]
          [pw : i64 (ir_access.ir-vreg-priority-word vr)]
          [tlw : u64 (ir_access.ir-type-layout-word td)]
          [hoist? : bool (ir_access.ir-instr-can-hoist? inst blk)]
          [sc : i32
            (ir_access.ir-strength-score inst.op inst.aux blk.loop-depth)]
          [g0 : i64 (leaf-g bmw (+ pw cw) (cast blk.loop-depth : i64))]
          [h0 : i64 (leaf-h dig gk idx)]
          [comb : u64
            (bit-xor
              (bit-xor gk dig)
              (bit-xor
                bmw
                (bit-xor
                  tlw
                  (cast
                    (+
                      g0
                      (+
                        h0
                        (+
                          (cast sc : i64)
                          (if hoist?
                            13
                            5))))
                    : u64))))]
          (set! acc.hash (ir_access.ir-fnv-mix acc.hash comb))
          (set! acc.work (+ acc.work (bit-and (+ g0 h0) 63)))
          (when
            (and
              (< m.work.len (* ilen 2))
              (= (bit-and (+ idx ,local-idx) 31) 3))
            (let
              [wi : ir_types.IrWorkItem
                (ir_types.IrWorkItem
                  inst.id
                  inst.block
                  (cast (bit-and (+ g0 h0) 1023) : i32)
                  4)]
              [_p : i64 (ir_buf.ir-work-buf-push! (&mut m.work) wi)]
              unit))))
      (define (sweep-a!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 4096))
        (let
          [ilen : i64 m.instrs.len]
          [blen : i64 m.blocks.len]
          [sum : i64 0]
          [i : i64 ,local-idx]
          (while (< i ilen)
            (let
              [isl (ir_buf.ir-instr-view (& m.instrs))]
              [bsl (ir_buf.ir-block-view (& m.blocks))]
              [inst (& (array-ref isl i))]
              [blk (& (array-ref bsl (cast inst.block : i64)))]
              [cw : i64 (ir_access.ir-instr-cost-word inst)]
              [gk : u64 (ir_access.ir-instr-gvn-key inst)]
              [dig : u64 (ir_access.ir-instr-digest inst)]
              [bmw : u64 (ir_access.ir-block-metric-word blk)]
              [s0 : i64
                (leaf-a
                  (cast blk.loop-depth : i64)
                  (cast blk.exec-weight : i64)
                  (cast blk.len : i64))]
              [s1 : i64
                (leaf-b
                  (cast blk.start-idx : i64)
                  (cast inst.lhs : i64)
                  (cast inst.rhs : i64))]
              [s2 : i64 (leaf-c (cast inst.op : i64) inst.aux cw)]
              [s3 : i64
                (leaf-d
                  (cast inst.block : i64)
                  (cast blk.dom : i64)
                  (cast blk.loop-depth : i64))]
              [s4 : i64
                (leaf-e
                  (cast inst.use-count : i64)
                  (cast inst.cost : i64)
                  (cast inst.ty : i64))]
              [s5 : i64
                (leaf-f
                  (cast blk.dom : i64)
                  (cast blk.pred-count : i64)
                  (+ s0 s1))]
              [s6 : i64 (leaf-g bmw cw (cast blk.loop-depth : i64))]
              [s7 : i64 (leaf-h dig gk i)]
              (set! acc.mask (bit-or acc.mask 196671))
              (set!
                sum
                (+ sum (bit-and (+ s2 (+ s3 (+ s4 (+ s5 (+ s6 s7))))) 255))))
            (dispatch-a! m i acc)
            (dispatch-b! m i acc)
            (set! i (+ i 30)))
          (when
            (> blen 0)
            (set! acc.mask (bit-or acc.mask 64))
            (set! acc.hash (post-a sum blen acc.hash)))))
      (define (sweep-b!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 8192))
        (let
          [elen : i64 m.edges.len]
          [vlen : i64 m.vregs.len]
          [sum : i64 0]
          [e : i64
            (if (< ,local-idx elen)
              ,local-idx
              0)]
          (while (< e elen)
            (dispatch-c! m e acc)
            (set! sum (+ sum 1))
            (set! e (+ e 30)))
          (let
            [v : i64
              (if (< ,local-idx vlen)
                ,local-idx
                0)]
            (while (< v vlen)
              (dispatch-d! m v acc)
              (set! v (+ v 30))))
          (when
            (> vlen 0)
            (set! acc.mask (bit-or acc.mask 128))
            (set! acc.hash (post-b sum vlen acc.hash)))))
      (define (sweep-c!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 16384))
        (let
          [blen : i64 m.blocks.len]
          [bsl (ir_buf.ir-block-view (& m.blocks))]
          [b : i64
            (if (< ,local-idx blen)
              ,local-idx
              0)]
          (while (< b blen)
            (let
              [blk (& (array-ref bsl b))]
              [bmw : u64 (ir_access.ir-block-metric-word blk)]
              (set! acc.hash (ir_access.ir-fnv-mix acc.hash bmw))
              (set! acc.work (+ acc.work (cast (bit-and bmw 31) : i64))))
            (set! b (+ b 30)))))
      (define (sweep-d!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 524288))
        (let
          [ilen : i64 m.instrs.len]
          [blen : i64 m.blocks.len]
          [i : i64 ,local-idx]
          (while (< i ilen)
            (dispatch-e! m i acc)
            (set! i (+ i 30)))
          (let
            [bsl (ir_buf.ir-block-view (& m.blocks))]
            [b : i64
              (if (< ,local-idx blen)
                ,local-idx
                0)]
            (while (< b blen)
              (let
                [blk (& (array-ref bsl b))]
                [bmw : u64 (ir_access.ir-block-metric-word blk)]
                [sc : i64
                  (leaf-g
                    bmw
                    (cast blk.exec-weight : i64)
                    (cast blk.loop-depth : i64))]
                (set!
                  acc.hash
                  (ir_access.ir-fnv-mix acc.hash (bit-xor bmw (cast sc : u64))))
                (set! acc.work (+ acc.work (bit-and sc 31))))
              (set! b (+ b 30))))))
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