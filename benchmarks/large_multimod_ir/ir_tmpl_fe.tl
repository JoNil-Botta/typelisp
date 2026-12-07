;# benchmarks/large_multimod_ir/ir_tmpl_fe.tl - Frontend canonicalization & type-legalization stage macro.
(module ir_tmpl_fe)

(import stdlib.comptime)

(defmacro (make-fe-stage
  [tag : Expr]
  [stage-id : Expr]
  [local-idx : Expr]
  [salt : Expr]) : Module
  (let
    [tag-str : String
      (match tag
        [(Expr.Var s) s]
        [_ (comptime.comptime-error "ir_tmpl_fe: expected tag identifier")])]
    [mod-name : Expr
      (comptime.expr-var
        (comptime.string-append "large_multimod_ir.fe." tag-str))]
    `(begin
      (module ,mod-name)
      (import ir_types)
      (import ir_access)
      (import ir_buf)
      (define (leaf-a [op : i64] [ty : i64] [w : i64]) : i64
        (let
          [a : i64 (bit-xor (+ op ,salt) (shl (bit-and ty 15) 3))]
          [b : i64 (+ (* (bit-and a 4095) 17) (bit-and w 1023))]
          [c : i64 (bit-xor b (+ ,stage-id (shl (bit-and w 31) 2)))]
          [d : i64 (+ (* (bit-and c 2047) 13) (bit-and a 511))]
          [e : i64 (bit-xor d (+ (shl (bit-and op 15) 4) ,local-idx))]
          (+ (bit-and e 65535) (bit-and d 255))))
      (define (leaf-b [lhs : i64] [rhs : i64] [fl : i64]) : i64
        (let
          [x : i64 (bit-xor (+ lhs ,salt) (+ rhs ,local-idx))]
          [y : i64 (+ (* (bit-and x 2047) 29) (bit-and fl 63))]
          [z : i64 (bit-xor y (shl (bit-and lhs 63) 4))]
          [w : i64 (+ (* (bit-and z 2047) 19) (bit-and rhs 255))]
          [r : i64 (bit-xor w (+ ,stage-id (shl (bit-and fl 15) 3)))]
          (+ (bit-and r 65535) (bit-and w 127))))
      (define (leaf-c [cost : i64] [uses : i64] [depth : i64]) : i64
        (let
          [p : i64 (+ (* (bit-and cost 255) 11) (* (bit-and uses 255) 7))]
          [q : i64 (bit-xor (+ p ,salt) (shl (bit-and depth 15) 5))]
          [r : i64 (+ (* (bit-and q 2047) 13) ,stage-id)]
          [s : i64 (bit-xor r (+ (* (bit-and cost 63) 5) ,local-idx))]
          [t : i64 (+ (bit-and s 4095) (shl (bit-and uses 31) 2))]
          (+ (bit-and t 65535) (bit-and p 63))))
      (define (leaf-d [bid : i64] [dom : i64] [wt : i64]) : i64
        (let
          [d : i64 (bit-xor (+ bid ,salt) (+ dom ,local-idx))]
          [e : i64 (+ (* (bit-and d 2047) 19) (bit-and wt 511))]
          [f : i64 (bit-xor e (shl (bit-and dom 31) 3))]
          [g : i64 (+ (* (bit-and f 2047) 23) (bit-and bid 255))]
          [h : i64 (bit-xor g (+ ,stage-id (bit-and wt 127)))]
          (+ (bit-and h 65535) (bit-and d 127))))
      (define (leaf-e [ty : i64] [rc : i64] [aux : i64]) : i64
        (let
          [u : i64 (bit-xor (+ ty ,salt) (bit-and aux 1023))]
          [v : i64 (+ (* (bit-and u 2047) 23) (* (bit-and rc 15) 9))]
          [w : i64 (bit-xor v (+ ,stage-id (shl (bit-and ty 7) 6)))]
          [x : i64 (+ (* (bit-and w 2047) 17) (bit-and aux 255))]
          [y : i64 (bit-xor x (+ ,local-idx (shl (bit-and rc 7) 4)))]
          (+ (bit-and y 65535) (bit-and v 255))))
      (define (leaf-f [id : i64] [mark : i64] [prio : i64]) : i64
        (let
          [s : i64 (bit-xor (+ id ,salt) (+ mark ,local-idx))]
          [t : i64 (+ (* (bit-and s 2047) 31) (bit-and prio 1023))]
          [u : i64 (bit-xor t (shl (bit-and mark 31) 3))]
          [v : i64 (+ (* (bit-and u 2047) 11) (bit-and id 255))]
          [w : i64 (bit-xor v (+ ,stage-id (bit-and prio 63)))]
          (+ (bit-and w 65535) (bit-and s 511))))
      (define (leaf-g [cw : i64] [tlw : u64] [op : i64]) : i64
        (let
          [a : i64
            (bit-xor
              (+ (bit-and cw 2047) ,salt)
              (cast (bit-and tlw 2047) : i64))]
          [b : i64 (+ (* (bit-and a 2047) 27) (shl (bit-and op 15) 3))]
          [c : i64 (bit-xor b (+ ,stage-id ,local-idx))]
          [d : i64 (+ (* (bit-and c 2047) 13) (bit-and cw 255))]
          [e : i64 (bit-xor d (cast (bit-and (shr tlw 8) 511) : i64))]
          (+ (bit-and e 65535) (bit-and c 255))))
      (define (leaf-h [gk : u64] [dig : u64] [idx : i64]) : i64
        (let
          [a : i64 (bit-xor (cast (bit-and gk 4095) : i64) (+ ,salt idx))]
          [b : i64 (+ (* (bit-and a 2047) 29) (cast (bit-and dig 1023) : i64))]
          [c : i64 (bit-xor b (cast (bit-and (shr gk 12) 1023) : i64))]
          [d : i64 (+ (* (bit-and c 2047) 17) ,stage-id)]
          [e : i64 (bit-xor d (+ ,local-idx (bit-and idx 255)))]
          (+ (bit-and e 65535) (bit-and d 127))))
      (define (post-a [sum : i64] [count : i64] [h : u64]) : u64
        (let
          [x : u64 (bit-xor h (cast (+ sum ,salt) : u64))]
          [y : u64
            (* (bit-xor x (shl (cast count : u64) 9)) 0x9e3779b97f4a7c15)]
          [z : u64 (bit-xor y (shr y 27))]
          [w : u64
            (*
              (bit-xor z (cast (+ ,stage-id ,local-idx) : u64))
              0x517cc1b727220a95)]
          (bit-xor w (shr w 31))))
      (define (post-b [sum : i64] [edges : i64] [h : u64]) : u64
        (let
          [x : u64 (bit-xor h (cast (+ sum ,local-idx) : u64))]
          [y : u64
            (* (bit-xor x (shl (cast edges : u64) 11)) 0xbf58476d1ce4e5b9)]
          [z : u64 (bit-xor y (shr y 29))]
          [w : u64
            (* (bit-xor z (cast (+ ,salt ,stage-id) : u64)) 0x94d049bb133111eb)]
          (bit-xor w (shr w 27))))
      ;; Acyclic per-instruction canonicalizer
      (define (dispatch-a!
        [m : (&mut m ir_buf.IrModule)]
        [idx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 256))
        (let
          [ilen : i64 m.instrs.len]
          [isl (ir_buf.ir-instr-view-mut (&mut m.instrs))]
          [tsl (ir_buf.ir-type-view (& m.types))]
          [inst (&mut (array-ref isl idx))]
          [gkey : u64 (ir_access.ir-instr-gvn-key inst)]
          [cword : i64 (ir_access.ir-instr-cost-word inst)]
          [dig : u64 (ir_access.ir-instr-digest inst)]
          [tword : u64
            (ir_access.ir-type-layout-word
              (& (array-ref tsl (cast inst.ty : i64))))]
          [pair : i64 (ir_access.ir-canon-pair inst.op inst.lhs inst.rhs)]
          [new-lhs : i32 (cast (shr (cast pair : u64) 32) : i32)]
          [new-rhs : i32 (cast (bit-and (cast pair : u64) 0xffffffff) : i32)]
          (when
            (and (!= new-lhs inst.lhs) (< new-lhs inst.id) (< new-rhs inst.id))
            (set! inst.lhs new-lhs)
            (set! inst.rhs new-rhs)
            (set! inst.flags (bit-or inst.flags ir_types.flag-canon))
            (set! m.stats.instrs-peephole (+ m.stats.instrs-peephole 1)))
          (set! inst.stage-mark (cast (+ ,stage-id 1) : i32))
          (let
            [sc : i64
              (+
                (leaf-a (cast inst.op : i64) (cast inst.ty : i64) cword)
                (leaf-b
                  (cast inst.lhs : i64)
                  (cast inst.rhs : i64)
                  (cast inst.flags : i64)))]
            (set!
              acc.hash
              (ir_access.ir-fnv-mix acc.hash (bit-xor gkey (bit-xor dig tword))))
            (set! acc.work (+ acc.work (bit-and sc 127))))
          (when
            (and
              (< m.work.len (* ilen 2))
              (= (bit-and idx 7) (bit-and ,local-idx 7)))
            (let
              [wi : ir_types.IrWorkItem
                (ir_types.IrWorkItem
                  inst.id
                  inst.block
                  (cast (bit-and cword 1023) : i32)
                  (cast ,stage-id : i32))]
              [_p : i64 (ir_buf.ir-work-buf-push! (&mut m.work) wi)]
              unit))))
      ;; Acyclic per-instruction type-legalizer
      (define (dispatch-b!
        [m : (&mut m ir_buf.IrModule)]
        [idx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 512))
        (let
          [isl (ir_buf.ir-instr-view-mut (&mut m.instrs))]
          [tsl (ir_buf.ir-type-view (& m.types))]
          [bsl (ir_buf.ir-block-view (& m.blocks))]
          [t0 : i32 (array-ref isl idx).ty]
          [lhs-id : i32 (array-ref isl idx).lhs]
          [t1 : i32
            (if (>= lhs-id 0)
              (array-ref isl (cast lhs-id : i64)).ty
              t0)]
          [inst (&mut (array-ref isl idx))]
          [ok? : bool (ir_access.ir-type-compat? t0 t1 inst.op)]
          [lat : i32 (ir_access.ir-mir-latency inst.op t0 inst.flags)]
          [rc : i32 (ir_access.ir-reg-class-for t0 inst.op)]
          [tlw : u64
            (ir_access.ir-type-layout-word (& (array-ref tsl (cast t0 : i64))))]
          [bmw : u64
            (ir_access.ir-block-metric-word
              (& (array-ref bsl (cast inst.block : i64))))]
          (when
            ok?
            (set!
              inst.cost
              (if (> lat 0)
                lat
                1)))
          (let
            [v : i64
              (+
                (leaf-c
                  (cast inst.cost : i64)
                  (cast inst.use-count : i64)
                  (cast
                    (array-ref bsl (cast inst.block : i64)).loop-depth
                    : i64))
                (leaf-e (cast t0 : i64) (cast rc : i64) inst.aux))]
            (set!
              acc.hash
              (ir_access.ir-fnv-mix
                acc.hash
                (bit-xor tlw (bit-xor bmw (cast v : u64)))))
            (set! acc.work (+ acc.work (bit-and v 63))))))
      ;; Acyclic per-block CFG metric annotator
      (define (dispatch-c!
        [m : (&mut m ir_buf.IrModule)]
        [bidx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 1024))
        (let
          [blen : i64 m.blocks.len]
          [bsl (ir_buf.ir-block-view-mut (&mut m.blocks))]
          [blk (&mut (array-ref bsl bidx))]
          [bmw : u64 (ir_access.ir-block-metric-word blk)]
          [dscore : i64
            (leaf-d
              (cast blk.id : i64)
              (cast blk.dom : i64)
              (cast blk.exec-weight : i64))]
          [bonus : i32 (cast (bit-and dscore 3) : i32)]
          (set! blk.exec-weight (+ blk.exec-weight bonus))
          (set!
            blk.flags
            (bit-or blk.flags (cast (bit-and (+ ,local-idx 1) 15) : u32)))
          (set!
            acc.hash
            (ir_access.ir-fnv-mix acc.hash (bit-xor bmw (cast dscore : u64))))
          (set! acc.work (+ acc.work (cast bonus : i64)))
          (when
            (and
              (>= blk.succ0 0)
              (< m.edges.len (* blen 2))
              (= (bit-and bidx 7) (bit-and ,local-idx 7)))
            (let
              [ne : ir_types.IrEdge
                (ir_types.IrEdge blk.id blk.succ0 blk.exec-weight 2 0 4)]
              [_ep : i64 (ir_buf.ir-edge-buf-push! (&mut m.edges) ne)]
              unit))))
      ;; Acyclic per-edge priority updater
      (define (dispatch-d!
        [m : (&mut m ir_buf.IrModule)]
        [eidx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 2048))
        (let
          [esl (ir_buf.ir-edge-view-mut (&mut m.edges))]
          [bsl (ir_buf.ir-block-view (& m.blocks))]
          [e (&mut (array-ref esl eidx))]
          [ep : i64 (ir_access.ir-edge-priority e)]
          [src-m : u64
            (ir_access.ir-block-metric-word
              (& (array-ref bsl (cast e.src : i64))))]
          [dst-m : u64
            (ir_access.ir-block-metric-word
              (& (array-ref bsl (cast e.dst : i64))))]
          [fs : i64 (leaf-f eidx (cast e.kind : i64) ep)]
          (set! e.weight (+ e.weight (cast (bit-and fs 3) : i32)))
          (set! e.flags (bit-or e.flags 8))
          (set!
            acc.hash
            (ir_access.ir-fnv-mix
              acc.hash
              (bit-xor
                (bit-xor src-m dst-m)
                (bit-xor (cast ep : u64) (cast fs : u64)))))
          (set! acc.work (+ acc.work (bit-and (+ ep fs) 63)))))
      ;; Acyclic cross-table instruction/vreg/type/block consistency checker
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
          [pure? : bool (ir_access.ir-op-is-pure? inst.op inst.flags)]
          [comm? : bool (ir_access.ir-op-is-commutative? inst.op)]
          [lat : i32 (ir_access.ir-mir-latency inst.op inst.ty inst.flags)]
          [sc : i32
            (ir_access.ir-strength-score inst.op inst.aux blk.loop-depth)]
          [g0 : i64 (leaf-g (+ cw pw) tlw (cast inst.op : i64))]
          [h0 : i64 (leaf-h gk dig idx)]
          [extra : i64
            (+
              (if pure?
                7
                3)
              (if comm?
                5
                1))]
          [comb : u64
            (bit-xor
              (bit-xor gk dig)
              (bit-xor
                bmw
                (bit-xor
                  tlw
                  (cast
                    (+ g0 (+ h0 (+ extra (+ (cast lat : i64) (cast sc : i64)))))
                    : u64))))]
          (set! acc.hash (ir_access.ir-fnv-mix acc.hash comb))
          (set! acc.work (+ acc.work (bit-and (+ g0 h0) 63)))
          (when
            (and
              (< m.work.len (* ilen 2))
              (= (bit-and (+ idx ,local-idx) 31) 0))
            (let
              [wi : ir_types.IrWorkItem
                (ir_types.IrWorkItem
                  inst.id
                  inst.block
                  (cast (bit-and (+ cw pw) 1023) : i32)
                  1)]
              [_p : i64 (ir_buf.ir-work-buf-push! (&mut m.work) wi)]
              unit))))
      ;; Loop-bearing instruction canonicalization sweep (calls all 8 leaves -> |budget, depth-0 post-a -> |depth)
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
              [tsl (ir_buf.ir-type-view (& m.types))]
              [inst (& (array-ref isl i))]
              [cw : i64 (ir_access.ir-instr-cost-word inst)]
              [gk : u64 (ir_access.ir-instr-gvn-key inst)]
              [dig : u64 (ir_access.ir-instr-digest inst)]
              [tlw : u64
                (ir_access.ir-type-layout-word
                  (& (array-ref tsl (cast inst.ty : i64))))]
              [s0 : i64 (leaf-a (cast inst.op : i64) (cast inst.ty : i64) cw)]
              [s1 : i64
                (leaf-b
                  (cast inst.lhs : i64)
                  (cast inst.rhs : i64)
                  (cast inst.flags : i64))]
              [s2 : i64
                (leaf-c (cast inst.cost : i64) (cast inst.use-count : i64) 1)]
              [s3 : i64
                (leaf-d (cast inst.block : i64) (cast inst.vreg : i64) s0)]
              [s4 : i64
                (leaf-e (cast inst.ty : i64) (cast inst.op : i64) inst.aux)]
              [s5 : i64 (leaf-f i (cast inst.stage-mark : i64) (+ s1 s2))]
              [s6 : i64 (leaf-g cw tlw (cast inst.op : i64))]
              [s7 : i64 (leaf-h gk dig i)]
              (set! acc.mask (bit-or acc.mask 196671))
              (set! sum (+ sum (bit-and (+ s3 (+ s4 (+ s5 (+ s6 s7)))) 255)))
              (set!
                acc.hash
                (ir_access.ir-fnv-mix acc.hash (bit-xor gk (cast sum : u64)))))
            (dispatch-a! m i acc)
            (dispatch-b! m i acc)
            (set! i (+ i 30)))
          (when
            (> ilen 0)
            (set! acc.mask (bit-or acc.mask 64))
            (set! acc.hash (post-a sum ilen acc.hash)))))
      ;; Loop-bearing block & edge canonicalization sweep (depth-0 post-b -> |depth)
      (define (sweep-b!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 8192))
        (let
          [blen : i64 m.blocks.len]
          [elen : i64 m.edges.len]
          [sum : i64 0]
          [b : i64
            (if (< ,local-idx blen)
              ,local-idx
              0)]
          (while (< b blen)
            (let
              [bsl (ir_buf.ir-block-view (& m.blocks))]
              [bm : u64 (ir_access.ir-block-metric-word (& (array-ref bsl b)))]
              (set! sum (+ sum (cast (bit-and bm 255) : i64))))
            (dispatch-c! m b acc)
            (set! b (+ b 30)))
          (let
            [e : i64
              (if (< ,local-idx elen)
                ,local-idx
                0)]
            (while (< e elen)
              (dispatch-d! m e acc)
              (set! e (+ e 30))))
          (when
            (> blen 0)
            (set! acc.mask (bit-or acc.mask 128))
            (set! acc.hash (post-b sum elen acc.hash)))))
      ;; Loop-bearing type-table and vreg compatibility pass
      (define (sweep-c!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 16384))
        (let
          [vlen : i64 m.vregs.len]
          [tsl (ir_buf.ir-type-view (& m.types))]
          [vsl (ir_buf.ir-vreg-view-mut (&mut m.vregs))]
          [v : i64
            (if (< ,local-idx vlen)
              ,local-idx
              0)]
          (while (< v vlen)
            (let
              [vr (&mut (array-ref vsl v))]
              [pw : i64 (ir_access.ir-vreg-priority-word vr)]
              [tlw : u64
                (ir_access.ir-type-layout-word
                  (& (array-ref tsl (cast vr.ty : i64))))]
              [rc : i32
                (ir_access.ir-reg-class-for vr.ty (cast (bit-and pw 15) : i32))]
              (set! vr.reg-class rc)
              (set!
                acc.hash
                (ir_access.ir-fnv-mix acc.hash (bit-xor tlw (cast pw : u64))))
              (set! acc.work (+ acc.work (bit-and pw 15))))
            (set! v (+ v 30)))))
      ;; Loop-bearing cross-table canonicalization verifier & digest sweep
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
            [tsl (ir_buf.ir-type-view (& m.types))]
            [b : i64
              (if (< ,local-idx blen)
                ,local-idx
                0)]
            (while (< b blen)
              (let
                [blk (& (array-ref bsl b))]
                [bmw : u64 (ir_access.ir-block-metric-word blk)]
                [tlw : u64
                  (ir_access.ir-type-layout-word
                    (& (array-ref tsl (bit-and b 7))))]
                [sc : i64
                  (leaf-g
                    (cast blk.exec-weight : i64)
                    tlw
                    (cast blk.loop-depth : i64))]
                (set!
                  acc.hash
                  (ir_access.ir-fnv-mix
                    acc.hash
                    (bit-xor bmw (bit-xor tlw (cast sc : u64)))))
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