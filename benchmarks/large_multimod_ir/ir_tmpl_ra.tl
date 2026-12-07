;# benchmarks/large_multimod_ir/ir_tmpl_ra.tl - Register allocation, coalescing & scheduling stage macro.
(module ir_tmpl_ra)

(import stdlib.comptime)

(defmacro (make-ra-stage
  [tag : Expr]
  [stage-id : Expr]
  [local-idx : Expr]
  [salt : Expr]) : Module
  (let
    [tag-str : String
      (match tag
        [(Expr.Var s) s]
        [_ (comptime.comptime-error "ir_tmpl_ra: expected tag identifier")])]
    [mod-name : Expr
      (comptime.expr-var
        (comptime.string-append "large_multimod_ir.ra." tag-str))]
    `(begin
      (module ,mod-name)
      (import ir_types)
      (import ir_access)
      (import ir_buf)
      (define (leaf-a [pw : i64] [rc : i64] [hint : i64]) : i64
        (let
          [a : i64
            (bit-xor
              (+ (bit-and pw 2047) ,salt)
              (+ (shl (bit-and rc 7) 4) (bit-and hint 31)))]
          [b : i64 (+ (* (bit-and a 2047) 17) ,stage-id)]
          [c : i64 (bit-xor b (shl (bit-and hint 15) 3))]
          [d : i64 (+ (* (bit-and c 2047) 13) ,local-idx)]
          [e : i64 (bit-xor d (bit-and pw 255))]
          (+ (bit-and e 65535) (bit-and a 255))))
      (define (leaf-b [uses : i64] [lu : i64] [ty : i64]) : i64
        (let
          [x : i64 (bit-xor (+ uses ,salt) (+ (bit-and lu 511) ,local-idx))]
          [y : i64 (+ (* (bit-and x 2047) 29) (shl (bit-and ty 7) 3))]
          [z : i64 (bit-xor y (shl (bit-and uses 31) 2))]
          [w : i64 (+ (* (bit-and z 2047) 19) ,stage-id)]
          [r : i64 (bit-xor w (bit-and lu 127))]
          (+ (bit-and r 65535) (bit-and y 127))))
      (define (leaf-c [dreg : i64] [s0 : i64] [s1 : i64]) : i64
        (let
          [p : i64
            (+ (* (bit-and dreg 31) 13) (+ (bit-and s0 63) (bit-and s1 63)))]
          [q : i64 (bit-xor (+ p ,salt) ,local-idx)]
          [r : i64 (+ (* (bit-and q 2047) 11) ,stage-id)]
          [s : i64 (bit-xor r (shl (bit-and dreg 15) 4))]
          [t : i64 (+ (* (bit-and s 2047) 7) (bit-and s0 63))]
          (+ (bit-and t 65535) (bit-and p 63))))
      (define (leaf-d [lat : i64] [bk : i64] [op : i64]) : i64
        (let
          [d : i64 (bit-xor (+ bk ,salt) (+ op ,local-idx))]
          [e : i64 (+ (* (bit-and d 2047) 19) (shl (bit-and lat 15) 4))]
          [f : i64 (bit-xor e (+ ,stage-id (bit-and op 31)))]
          [g : i64 (+ (* (bit-and f 2047) 23) (bit-and bk 511))]
          [h : i64 (bit-xor g (bit-and lat 31))]
          (+ (bit-and h 65535) (bit-and d 127))))
      (define (leaf-e [live : u64] [wt : i64] [dom : i64]) : i64
        (let
          [u : i64 (bit-xor (cast (bit-and live 2047) : i64) (+ ,salt dom))]
          [v : i64 (+ (* (bit-and u 2047) 23) (bit-and wt 511))]
          [w : i64 (bit-xor v (+ ,stage-id ,local-idx))]
          [x : i64
            (+ (* (bit-and w 2047) 13) (cast (bit-and (shr live 10) 511) : i64))]
          [y : i64 (bit-xor x (bit-and dom 255))]
          (+ (bit-and y 65535) (bit-and u 255))))
      (define (leaf-f [phys : i64] [slot : i64] [fl : i64]) : i64
        (let
          [s : i64 (bit-xor (+ phys ,salt) (+ slot ,local-idx))]
          [t : i64 (+ (* (bit-and s 2047) 31) (bit-and fl 127))]
          [u : i64 (bit-xor t (shl (bit-and phys 15) 3))]
          [v : i64 (+ (* (bit-and u 2047) 11) ,stage-id)]
          [w : i64 (bit-xor v (bit-and slot 255))]
          (+ (bit-and w 65535) (bit-and t 127))))
      (define (leaf-g [pw : i64] [enc : u64] [rc : i64]) : i64
        (let
          [a : i64
            (bit-xor
              (+ (bit-and pw 2047) ,salt)
              (cast (bit-and enc 2047) : i64))]
          [b : i64 (+ (* (bit-and a 2047) 27) (shl (bit-and rc 7) 4))]
          [c : i64 (bit-xor b (+ ,stage-id ,local-idx))]
          [d : i64
            (+ (* (bit-and c 2047) 19) (cast (bit-and (shr enc 12) 511) : i64))]
          [e : i64 (bit-xor d (bit-and pw 255))]
          (+ (bit-and e 65535) (bit-and c 255))))
      (define (leaf-h [bmw : u64] [enc : u64] [idx : i64]) : i64
        (let
          [a : i64 (bit-xor (cast (bit-and bmw 4095) : i64) (+ ,salt idx))]
          [b : i64 (+ (* (bit-and a 2047) 17) (cast (bit-and enc 1023) : i64))]
          [c : i64 (bit-xor b (cast (bit-and (shr bmw 10) 1023) : i64))]
          [d : i64 (+ (* (bit-and c 2047) 23) ,stage-id)]
          [e : i64 (bit-xor d (+ ,local-idx (bit-and idx 255)))]
          (+ (bit-and e 65535) (bit-and d 127))))
      (define (post-a [spills : i64] [vlen : i64] [h : u64]) : u64
        (let
          [x : u64 (bit-xor h (cast (+ spills ,salt) : u64))]
          [y : u64 (* (bit-xor x (shl (cast vlen : u64) 8)) 0x94d049bb133111eb)]
          [z : u64 (bit-xor y (shr y 29))]
          [w : u64
            (* (bit-xor z (cast (+ ,stage-id 149) : u64)) 0x9e3779b97f4a7c15)]
          (bit-xor w (shr w 31))))
      (define (post-b [coals : i64] [mlen : i64] [h : u64]) : u64
        (let
          [x : u64 (bit-xor h (cast (+ coals ,local-idx) : u64))]
          [y : u64
            (* (bit-xor x (shl (cast mlen : u64) 10)) 0x517cc1b727220a95)]
          [z : u64 (bit-xor y (shr y 27))]
          [w : u64
            (* (bit-xor z (cast (+ ,salt 157) : u64)) 0xbf58476d1ce4e5b9)]
          (bit-xor w (shr w 29))))
      ;; Acyclic vreg physical-register / spill allocator
      (define (dispatch-a!
        [m : (&mut m ir_buf.IrModule)]
        [vidx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 256))
        (let
          [vsl (ir_buf.ir-vreg-view-mut (&mut m.vregs))]
          [vr (&mut (array-ref vsl vidx))]
          [pw : i64 (ir_access.ir-vreg-priority-word vr)]
          [v : i64
            (+
              (leaf-a pw (cast vr.reg-class : i64) (cast vr.hint : i64))
              (leaf-b
                (cast vr.use-count : i64)
                (cast vr.loop-uses : i64)
                (cast vr.ty : i64)))]
          [cand-reg : i32 (cast (bit-and (+ (cast vr.hint : i64) v) 15) : i32)]
          (if (or (> vr.loop-uses 0) (> pw 24))
            (begin
              (set! vr.phys-reg cand-reg)
              (set! vr.spill-slot -1))
            (begin
              (set! vr.phys-reg -1)
              (set! vr.spill-slot (cast (bit-and vidx 255) : i32))
              (set! m.stats.spills (+ m.stats.spills 1))))
          (set!
            acc.hash
            (ir_access.ir-fnv-mix
              acc.hash
              (bit-xor (cast pw : u64) (cast v : u64))))
          (set! acc.work (+ acc.work (bit-and v 63)))))
      ;; Acyclic MIR copy-coalescing & register rewriter
      (define (dispatch-b!
        [m : (&mut m ir_buf.IrModule)]
        [midx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 512))
        (let
          [msl (ir_buf.ir-mir-view-mut (&mut m.mir))]
          [mop (&mut (array-ref msl midx))]
          [enc : u64 (ir_access.ir-mir-encode-word mop)]
          [v : i64
            (+
              (leaf-c
                (cast mop.dst-reg : i64)
                (cast mop.src0-reg : i64)
                (cast mop.src1-reg : i64))
              (leaf-d
                (cast mop.latency : i64)
                (cast mop.block : i64)
                (cast mop.opcode : i64)))]
          (when
            (and (!= mop.dst-reg mop.src0-reg) (= (bit-and v 3) 0))
            (set!
              mop.dst-reg
              (cast (bit-and (cast mop.src0-reg : i64) 15) : i32))
            (set! m.stats.coalesces (+ m.stats.coalesces 1)))
          (set!
            acc.hash
            (ir_access.ir-fnv-mix acc.hash (bit-xor enc (cast v : u64))))
          (set! acc.work (+ acc.work (bit-and v 63)))))
      ;; Acyclic block register-pressure & live-range verifier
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
            (leaf-e
              (bit-xor blk.live-in blk.live-out)
              (cast blk.exec-weight : i64)
              (cast blk.dom : i64))]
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
                  (cast (bit-and v 255) : i32)
                  6)]
              [_p : i64 (ir_buf.ir-work-buf-push! (&mut m.work) wi)]
              unit))))
      ;; Acyclic spill-slot / phys-reg finalizer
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
            (leaf-f
              (cast (+ vr.phys-reg 2) : i64)
              (cast (+ vr.spill-slot 2) : i64)
              (cast vr.flags : i64))]
          (set! vr.flags (bit-or vr.flags 16))
          (set!
            acc.hash
            (ir_access.ir-fnv-mix
              acc.hash
              (bit-xor (cast pw : u64) (cast v : u64))))
          (set! acc.work (+ acc.work (bit-and v 31)))))
      ;; Acyclic register-assignment & MIR schedule interference verifier
      (define (dispatch-e!
        [m : (&mut m ir_buf.IrModule)]
        [vidx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 262144))
        (let
          [ilen : i64 m.instrs.len]
          [mlen : i64 m.mir.len]
          [vsl (ir_buf.ir-vreg-view (& m.vregs))]
          [isl (ir_buf.ir-instr-view (& m.instrs))]
          [bsl (ir_buf.ir-block-view (& m.blocks))]
          [msl (ir_buf.ir-mir-view (& m.mir))]
          [tsl (ir_buf.ir-type-view (& m.types))]
          [vr (& (array-ref vsl vidx))]
          [def-i : i64
            (if (and (>= vr.def-instr 0) (< (cast vr.def-instr : i64) ilen))
              (cast vr.def-instr : i64)
              0)]
          [inst (& (array-ref isl def-i))]
          [blk (& (array-ref bsl (cast inst.block : i64)))]
          [mop
            (&
              (array-ref
                msl
                (if (< vidx mlen)
                  vidx
                  (bit-and vidx 63))))]
          [td (& (array-ref tsl (cast vr.ty : i64)))]
          [pw : i64 (ir_access.ir-vreg-priority-word vr)]
          [enc : u64 (ir_access.ir-mir-encode-word mop)]
          [bmw : u64 (ir_access.ir-block-metric-word blk)]
          [dig : u64 (ir_access.ir-instr-digest inst)]
          [tlw : u64 (ir_access.ir-type-layout-word td)]
          [rc : i32 (ir_access.ir-reg-class-for vr.ty inst.op)]
          [g0 : i64 (leaf-g pw enc (cast rc : i64))]
          [h0 : i64 (leaf-h bmw enc vidx)]
          [comb : u64
            (bit-xor
              (bit-xor enc dig)
              (bit-xor bmw (bit-xor tlw (cast (+ g0 (+ h0 pw)) : u64))))]
          (set! acc.hash (ir_access.ir-fnv-mix acc.hash comb))
          (set! acc.work (+ acc.work (bit-and (+ g0 h0) 63)))
          (when
            (and
              (< m.work.len (* ilen 2))
              (= (bit-and (+ vidx ,local-idx) 31) 5))
            (let
              [wi : ir_types.IrWorkItem
                (ir_types.IrWorkItem
                  inst.id
                  inst.block
                  (cast (bit-and (+ g0 h0) 1023) : i32)
                  6)]
              [_p : i64 (ir_buf.ir-work-buf-push! (&mut m.work) wi)]
              unit))))
      (define (sweep-a!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 4096))
        (let
          [vlen : i64 m.vregs.len]
          [mlen : i64 m.mir.len]
          [sum : i64 0]
          [v : i64 ,local-idx]
          (while (< v vlen)
            (let
              [vsl (ir_buf.ir-vreg-view (& m.vregs))]
              [msl (ir_buf.ir-mir-view (& m.mir))]
              [bsl (ir_buf.ir-block-view (& m.blocks))]
              [vr (& (array-ref vsl v))]
              [pw : i64 (ir_access.ir-vreg-priority-word vr)]
              [mop
                (&
                  (array-ref
                    msl
                    (if (< v mlen)
                      v
                      (bit-and v 63))))]
              [enc : u64 (ir_access.ir-mir-encode-word mop)]
              [bmw : u64
                (ir_access.ir-block-metric-word
                  (& (array-ref bsl (cast mop.block : i64))))]
              [s0 : i64
                (leaf-a pw (cast vr.reg-class : i64) (cast vr.hint : i64))]
              [s1 : i64
                (leaf-b
                  (cast vr.use-count : i64)
                  (cast vr.loop-uses : i64)
                  (cast vr.ty : i64))]
              [s2 : i64
                (leaf-c
                  (cast vr.hint : i64)
                  (cast vr.reg-class : i64)
                  (cast vr.ty : i64))]
              [s3 : i64 (leaf-d 2 (cast vr.def-instr : i64) (cast vr.ty : i64))]
              [s4 : i64
                (leaf-e (cast pw : u64) (+ s0 s1) (cast vr.def-instr : i64))]
              [s5 : i64
                (leaf-f
                  (+ s2 s3)
                  (cast vr.use-count : i64)
                  (cast vr.flags : i64))]
              [s6 : i64 (leaf-g pw enc (cast vr.reg-class : i64))]
              [s7 : i64 (leaf-h bmw enc v)]
              (set! acc.mask (bit-or acc.mask 196671))
              (set! sum (+ sum (bit-and (+ s4 (+ s5 (+ s6 s7))) 255))))
            (dispatch-a! m v acc)
            (dispatch-d! m v acc)
            (set! v (+ v 30)))
          (when
            (> vlen 0)
            (set! acc.mask (bit-or acc.mask 64))
            (set! acc.hash (post-a sum vlen acc.hash)))))
      (define (sweep-b!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 8192))
        (let
          [mlen : i64 m.mir.len]
          [blen : i64 m.blocks.len]
          [sum : i64 0]
          [k : i64
            (if (< ,local-idx mlen)
              ,local-idx
              0)]
          (while (< k mlen)
            (dispatch-b! m k acc)
            (set! sum (+ sum 1))
            (set! k (+ k 30)))
          (let
            [b : i64
              (if (< ,local-idx blen)
                ,local-idx
                0)]
            (while (< b blen)
              (dispatch-c! m b acc)
              (set! b (+ b 30))))
          (when
            (> mlen 0)
            (set! acc.mask (bit-or acc.mask 128))
            (set! acc.hash (post-b sum mlen acc.hash)))))
      (define (sweep-c!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 16384))
        (let
          [mlen : i64 m.mir.len]
          [msl (ir_buf.ir-mir-view (& m.mir))]
          [lat-sum : i64 0]
          [k : i64
            (if (< ,local-idx mlen)
              ,local-idx
              0)]
          (while (< k mlen)
            (let
              [mop (& (array-ref msl k))]
              [enc : u64 (ir_access.ir-mir-encode-word mop)]
              (set! lat-sum (+ lat-sum (cast mop.latency : i64)))
              (set!
                acc.hash
                (ir_access.ir-fnv-mix
                  acc.hash
                  (bit-xor enc (cast lat-sum : u64)))))
            (set! k (+ k 30)))
          (set! acc.work (+ acc.work (bit-and lat-sum 255)))))
      (define (sweep-d!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 524288))
        (let
          [vlen : i64 m.vregs.len]
          [mlen : i64 m.mir.len]
          [v : i64 ,local-idx]
          (while (< v vlen)
            (dispatch-e! m v acc)
            (set! v (+ v 30)))
          (let
            [msl (ir_buf.ir-mir-view (& m.mir))]
            [k : i64
              (if (< ,local-idx mlen)
                ,local-idx
                0)]
            (while (< k mlen)
              (let
                [mop (& (array-ref msl k))]
                [enc : u64 (ir_access.ir-mir-encode-word mop)]
                [sc : i64
                  (leaf-g (cast mop.latency : i64) enc (cast mop.dst-reg : i64))]
                (set!
                  acc.hash
                  (ir_access.ir-fnv-mix acc.hash (bit-xor enc (cast sc : u64))))
                (set! acc.work (+ acc.work (bit-and sc 31))))
              (set! k (+ k 30))))))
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