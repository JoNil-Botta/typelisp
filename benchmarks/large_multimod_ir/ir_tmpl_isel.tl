;# benchmarks/large_multimod_ir/ir_tmpl_isel.tl - Instruction selection & Machine-IR lowering stage macro.
(module ir_tmpl_isel)

(import stdlib.comptime)

(defmacro (make-isel-stage
  [tag : Expr]
  [stage-id : Expr]
  [local-idx : Expr]
  [salt : Expr]) : Module
  (let
    [tag-str : String
      (match tag
        [(Expr.Var s) s]
        [_ (comptime.comptime-error "ir_tmpl_isel: expected tag identifier")])]
    [mod-name : Expr
      (comptime.expr-var
        (comptime.string-append "large_multimod_ir.isel." tag-str))]
    `(begin
      (module ,mod-name)
      (import ir_types)
      (import ir_access)
      (import ir_buf)
      (define (leaf-a [op : i64] [ty : i64] [lat : i64]) : i64
        (let
          [a : i64
            (bit-xor (+ op ,salt) (+ (shl (bit-and ty 7) 4) (bit-and lat 31)))]
          [b : i64 (+ (* (bit-and a 2047) 17) ,stage-id)]
          [c : i64 (bit-xor b (shl (bit-and op 15) 3))]
          [d : i64 (+ (* (bit-and c 2047) 13) ,local-idx)]
          [e : i64 (bit-xor d (bit-and lat 63))]
          (+ (bit-and e 65535) (bit-and a 255))))
      (define (leaf-b [dst : i64] [s0 : i64] [s1 : i64]) : i64
        (let
          [x : i64 (bit-xor (+ dst ,salt) (+ (bit-and s0 63) (bit-and s1 63)))]
          [y : i64 (+ (* (bit-and x 2047) 29) ,local-idx)]
          [z : i64 (bit-xor y (shl (bit-and dst 31) 3))]
          [w : i64 (+ (* (bit-and z 2047) 19) ,stage-id)]
          [r : i64 (bit-xor w (+ (bit-and s0 31) (bit-and s1 31)))]
          (+ (bit-and r 65535) (bit-and y 127))))
      (define (leaf-c [imm : i64] [rc : i64] [fl : i64]) : i64
        (let
          [p : i64 (+ (* (bit-and rc 15) 13) (bit-and imm 1023))]
          [q : i64 (bit-xor (+ p ,salt) (bit-and fl 127))]
          [r : i64 (+ (* (bit-and q 2047) 11) ,stage-id)]
          [s : i64 (bit-xor r (+ ,local-idx (shl (bit-and rc 7) 4)))]
          [t : i64 (+ (* (bit-and s 2047) 7) (bit-and imm 255))]
          (+ (bit-and t 65535) (bit-and p 63))))
      (define (leaf-d [bk : i64] [cost : i64] [uses : i64]) : i64
        (let
          [d : i64 (bit-xor (+ bk ,salt) (+ cost ,local-idx))]
          [e : i64 (+ (* (bit-and d 2047) 19) (bit-and uses 255))]
          [f : i64 (bit-xor e (shl (bit-and cost 15) 4))]
          [g : i64 (+ (* (bit-and f 2047) 23) ,stage-id)]
          [h : i64 (bit-xor g (bit-and bk 511))]
          (+ (bit-and h 65535) (bit-and d 127))))
      (define (leaf-e [mop : i64] [lat : i64] [enc-lo : i64]) : i64
        (let
          [u : i64 (bit-xor (+ mop ,salt) (bit-and enc-lo 1023))]
          [v : i64 (+ (* (bit-and u 2047) 23) (* (bit-and lat 31) 7))]
          [w : i64 (bit-xor v (+ ,stage-id ,local-idx))]
          [x : i64 (+ (* (bit-and w 2047) 17) (bit-and mop 255))]
          [y : i64 (bit-xor x (shl (bit-and lat 15) 3))]
          (+ (bit-and y 65535) (bit-and u 255))))
      (define (leaf-f [w-id : i64] [prio : i64] [mlen : i64]) : i64
        (let
          [s : i64 (bit-xor (+ w-id ,salt) (+ prio ,local-idx))]
          [t : i64 (+ (* (bit-and s 2047) 31) (bit-and mlen 1023))]
          [u : i64 (bit-xor t (shl (bit-and prio 31) 2))]
          [v : i64 (+ (* (bit-and u 2047) 13) ,stage-id)]
          [w : i64 (bit-xor v (bit-and w-id 255))]
          (+ (bit-and w 65535) (bit-and t 127))))
      (define (leaf-g [enc : u64] [tlw : u64] [lat : i64]) : i64
        (let
          [a : i64
            (bit-xor (cast (bit-and enc 4095) : i64) (+ ,salt (bit-and lat 63)))]
          [b : i64 (+ (* (bit-and a 2047) 27) (cast (bit-and tlw 1023) : i64))]
          [c : i64 (bit-xor b (+ ,stage-id ,local-idx))]
          [d : i64
            (+ (* (bit-and c 2047) 17) (cast (bit-and (shr enc 12) 511) : i64))]
          [e : i64 (bit-xor d (cast (bit-and (shr tlw 8) 255) : i64))]
          (+ (bit-and e 65535) (bit-and c 255))))
      (define (leaf-h [dig : u64] [bmw : u64] [idx : i64]) : i64
        (let
          [a : i64 (bit-xor (cast (bit-and dig 4095) : i64) (+ ,salt idx))]
          [b : i64 (+ (* (bit-and a 2047) 19) (cast (bit-and bmw 1023) : i64))]
          [c : i64 (bit-xor b (cast (bit-and (shr dig 11) 1023) : i64))]
          [d : i64 (+ (* (bit-and c 2047) 29) ,stage-id)]
          [e : i64 (bit-xor d (+ ,local-idx (bit-and idx 255)))]
          (+ (bit-and e 65535) (bit-and d 127))))
      (define (post-a [emitted : i64] [mlen : i64] [h : u64]) : u64
        (let
          [x : u64 (bit-xor h (cast (+ emitted ,salt) : u64))]
          [y : u64 (* (bit-xor x (shl (cast mlen : u64) 9)) 0x9e3779b97f4a7c15)]
          [z : u64 (bit-xor y (shr y 27))]
          [w : u64
            (* (bit-xor z (cast (+ ,stage-id 113) : u64)) 0x517cc1b727220a95)]
          (bit-xor w (shr w 31))))
      (define (post-b [folded : i64] [mlen : i64] [h : u64]) : u64
        (let
          [x : u64 (bit-xor h (cast (+ folded ,local-idx) : u64))]
          [y : u64 (* (bit-xor x (shl (cast mlen : u64) 7)) 0xbf58476d1ce4e5b9)]
          [z : u64 (bit-xor y (shr y 29))]
          [w : u64
            (* (bit-xor z (cast (+ ,salt 127) : u64)) 0x94d049bb133111eb)]
          (bit-xor w (shr w 27))))
      ;; Acyclic IR -> MIR instruction selector
      (define (dispatch-a!
        [m : (&mut m ir_buf.IrModule)]
        [idx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 256))
        (let
          [isl (ir_buf.ir-instr-view-mut (&mut m.instrs))]
          [tsl (ir_buf.ir-type-view (& m.types))]
          [inst (&mut (array-ref isl idx))]
          [tlw : u64
            (ir_access.ir-type-layout-word
              (& (array-ref tsl (cast inst.ty : i64))))]
          [cw : i64 (ir_access.ir-instr-cost-word inst)]
          [lat : i32 (ir_access.ir-mir-latency inst.op inst.ty inst.flags)]
          [rc : i32 (ir_access.ir-reg-class-for inst.ty inst.op)]
          [mop-code : i32 (+ (* inst.op 4) rc)]
          [dreg : i32 (cast (bit-and (cast inst.vreg : i64) 31) : i32)]
          [s0 : i32
            (if (>= inst.lhs 0)
              (cast (bit-and (cast inst.lhs : i64) 31) : i32)
              0)]
          [s1 : i32
            (if (>= inst.rhs 0)
              (cast (bit-and (cast inst.rhs : i64) 31) : i32)
              0)]
          [mop : ir_types.IrMirOp
            (ir_types.IrMirOp
              mop-code
              dreg
              s0
              s1
              inst.aux
              inst.block
              (if (> lat 0)
                lat
                1)
              (bit-or inst.flags ir_types.flag-lowered))]
          [_mi : i64 (ir_buf.ir-mir-buf-push! (&mut m.mir) mop)]
          (set! inst.flags (bit-or inst.flags ir_types.flag-lowered))
          (set! m.stats.mir-emitted (+ m.stats.mir-emitted 1))
          (let
            [v : i64
              (+
                (leaf-a
                  (cast inst.op : i64)
                  (cast inst.ty : i64)
                  (cast lat : i64))
                (leaf-b (cast dreg : i64) (cast s0 : i64) (cast s1 : i64)))]
            (set!
              acc.hash
              (ir_access.ir-fnv-mix
                acc.hash
                (bit-xor tlw (bit-xor (cast cw : u64) (cast v : u64)))))
            (set! acc.work (+ acc.work (bit-and v 63))))))
      ;; Acyclic addressing-mode & immediate folder emitting fused MIR op
      (define (dispatch-b!
        [m : (&mut m ir_buf.IrModule)]
        [idx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 512))
        (let
          [isl (ir_buf.ir-instr-view (& m.instrs))]
          [inst (& (array-ref isl idx))]
          [dig : u64 (ir_access.ir-instr-digest inst)]
          [rc : i32 (ir_access.ir-reg-class-for inst.ty inst.op)]
          [v : i64
            (+
              (leaf-c inst.aux (cast rc : i64) (cast inst.flags : i64))
              (leaf-d
                (cast inst.block : i64)
                (cast inst.cost : i64)
                (cast inst.use-count : i64)))]
          (when
            (and
              (or
                (= inst.op ir_types.op-load)
                (= inst.op ir_types.op-store)
                (= inst.op ir_types.op-mul))
              (< m.mir.len (* m.instrs.len 2)))
            (let
              [fmop : ir_types.IrMirOp
                (ir_types.IrMirOp
                  (+ 64 inst.op)
                  (cast (bit-and (cast inst.vreg : i64) 31) : i32)
                  (cast (bit-and (+ (cast inst.lhs : i64) 32) 31) : i32)
                  (cast (bit-and v 31) : i32)
                  (+ inst.aux ,salt)
                  inst.block
                  2
                  (bit-or inst.flags 256))]
              [_p : i64 (ir_buf.ir-mir-buf-push! (&mut m.mir) fmop)]
              (set! m.stats.mir-emitted (+ m.stats.mir-emitted 1))))
          (set!
            acc.hash
            (ir_access.ir-fnv-mix acc.hash (bit-xor dig (cast v : u64))))
          (set! acc.work (+ acc.work (bit-and v 63)))))
      ;; Acyclic MIR peephole & latency normalizer
      (define (dispatch-c!
        [m : (&mut m ir_buf.IrModule)]
        [midx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 1024))
        (let
          [msl (ir_buf.ir-mir-view-mut (&mut m.mir))]
          [mop (&mut (array-ref msl midx))]
          [enc : u64 (ir_access.ir-mir-encode-word mop)]
          [v : i64
            (leaf-e
              (cast mop.opcode : i64)
              (cast mop.latency : i64)
              (cast (bit-and enc 2047) : i64))]
          (when
            (and (> mop.latency 2) (= (bit-and v 7) 0))
            (set! mop.latency (- mop.latency 1))
            (set! m.stats.instrs-peephole (+ m.stats.instrs-peephole 1)))
          (set!
            acc.hash
            (ir_access.ir-fnv-mix acc.hash (bit-xor enc (cast v : u64))))
          (set! acc.work (+ acc.work (bit-and v 31)))))
      ;; Acyclic worklist-driven auxiliary MIR scorer
      (define (dispatch-d!
        [m : (&mut m ir_buf.IrModule)]
        [widx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 2048))
        (let
          [wsl (ir_buf.ir-work-view (& m.work))]
          [wi (& (array-ref wsl widx))]
          [v : i64
            (leaf-f (cast wi.instr-id : i64) (cast wi.priority : i64) m.mir.len)]
          (set!
            acc.hash
            (ir_access.ir-fnv-mix
              acc.hash
              (bit-xor (cast wi.priority : u64) (cast v : u64))))
          (set! acc.work (+ acc.work (bit-and v 31)))))
      ;; Acyclic MIR encoding & latency/type cross-verifier
      (define (dispatch-e!
        [m : (&mut m ir_buf.IrModule)]
        [midx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 262144))
        (let
          [mlen : i64 m.mir.len]
          [ilen : i64 m.instrs.len]
          [msl (ir_buf.ir-mir-view (& m.mir))]
          [bsl (ir_buf.ir-block-view (& m.blocks))]
          [tsl (ir_buf.ir-type-view (& m.types))]
          [isl (ir_buf.ir-instr-view (& m.instrs))]
          [mop (& (array-ref msl midx))]
          [blk (& (array-ref bsl (cast mop.block : i64)))]
          [td (& (array-ref tsl (bit-and (cast mop.opcode : i64) 7)))]
          [inst
            (&
              (array-ref
                isl
                (if (< midx ilen)
                  midx
                  (bit-and midx 63))))]
          [enc : u64 (ir_access.ir-mir-encode-word mop)]
          [bmw : u64 (ir_access.ir-block-metric-word blk)]
          [tlw : u64 (ir_access.ir-type-layout-word td)]
          [dig : u64 (ir_access.ir-instr-digest inst)]
          [cw : i64 (ir_access.ir-instr-cost-word inst)]
          [lat : i32 (ir_access.ir-mir-latency inst.op inst.ty mop.flags)]
          [g0 : i64
            (leaf-g enc tlw (+ (cast mop.latency : i64) (cast lat : i64)))]
          [h0 : i64 (leaf-h dig bmw midx)]
          [comb : u64
            (bit-xor
              (bit-xor enc dig)
              (bit-xor bmw (bit-xor tlw (cast (+ g0 (+ h0 cw)) : u64))))]
          (set! acc.hash (ir_access.ir-fnv-mix acc.hash comb))
          (set! acc.work (+ acc.work (bit-and (+ g0 h0) 63)))
          (when
            (and
              (< m.work.len (* ilen 2))
              (< midx mlen)
              (= (bit-and (+ midx ,local-idx) 31) 4))
            (let
              [wi : ir_types.IrWorkItem
                (ir_types.IrWorkItem
                  inst.id
                  mop.block
                  (cast (bit-and (+ g0 h0) 1023) : i32)
                  5)]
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
              [cw : i64 (ir_access.ir-instr-cost-word inst)]
              [dig : u64 (ir_access.ir-instr-digest inst)]
              [bmw : u64
                (ir_access.ir-block-metric-word
                  (& (array-ref bsl (cast inst.block : i64))))]
              [tlw : u64
                (ir_access.ir-type-layout-word
                  (& (array-ref tsl (cast inst.ty : i64))))]
              [s0 : i64
                (leaf-a
                  (cast inst.op : i64)
                  (cast inst.ty : i64)
                  (cast inst.cost : i64))]
              [s1 : i64
                (leaf-b
                  (cast inst.vreg : i64)
                  (cast inst.lhs : i64)
                  (cast inst.rhs : i64))]
              [s2 : i64
                (leaf-c inst.aux (cast inst.ty : i64) (cast inst.flags : i64))]
              [s3 : i64
                (leaf-d
                  (cast inst.block : i64)
                  (cast inst.cost : i64)
                  (cast inst.use-count : i64))]
              [s4 : i64 (leaf-e (cast inst.op : i64) (cast inst.cost : i64) cw)]
              [s5 : i64 (leaf-f i (+ s0 s1) m.mir.len)]
              [s6 : i64 (leaf-g dig tlw (cast inst.cost : i64))]
              [s7 : i64 (leaf-h dig bmw i)]
              (set! acc.mask (bit-or acc.mask 196671))
              (set!
                sum
                (+ sum (bit-and (+ s2 (+ s3 (+ s4 (+ s5 (+ s6 s7))))) 255))))
            (dispatch-a! m i acc)
            (dispatch-b! m i acc)
            (set! i (+ i 30)))
          (when
            (> ilen 0)
            (set! acc.mask (bit-or acc.mask 64))
            (set! acc.hash (post-a sum m.mir.len acc.hash)))))
      (define (sweep-b!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 8192))
        (let
          [mlen : i64 m.mir.len]
          [wlen : i64 m.work.len]
          [sum : i64 0]
          [k : i64
            (if (< ,local-idx mlen)
              ,local-idx
              0)]
          (while (< k mlen)
            (dispatch-c! m k acc)
            (set! sum (+ sum 1))
            (set! k (+ k 30)))
          (let
            [w : i64
              (if (< ,local-idx wlen)
                ,local-idx
                0)]
            (while (< w wlen)
              (dispatch-d! m w acc)
              (set! w (+ w 30))))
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
          [k : i64
            (if (< ,local-idx mlen)
              ,local-idx
              0)]
          (while (< k mlen)
            (let
              [enc : u64 (ir_access.ir-mir-encode-word (& (array-ref msl k)))]
              (set! acc.hash (ir_access.ir-fnv-mix acc.hash enc))
              (set! acc.work (+ acc.work (cast (bit-and enc 15) : i64))))
            (set! k (+ k 30)))))
      (define (sweep-d!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 524288))
        (let
          [mlen : i64 m.mir.len]
          [k : i64
            (if (< ,local-idx mlen)
              ,local-idx
              0)]
          (while (< k mlen)
            (dispatch-e! m k acc)
            (set! k (+ k 30)))
          (let
            [msl (ir_buf.ir-mir-view (& m.mir))]
            [tsl (ir_buf.ir-type-view (& m.types))]
            [j : i64
              (if (< ,local-idx mlen)
                ,local-idx
                0)]
            (while (< j mlen)
              (let
                [mop (& (array-ref msl j))]
                [enc : u64 (ir_access.ir-mir-encode-word mop)]
                [tlw : u64
                  (ir_access.ir-type-layout-word
                    (& (array-ref tsl (bit-and j 7))))]
                [sc : i64 (leaf-g enc tlw (cast mop.latency : i64))]
                (set!
                  acc.hash
                  (ir_access.ir-fnv-mix acc.hash (bit-xor enc (cast sc : u64))))
                (set! acc.work (+ acc.work (bit-and sc 31))))
              (set! j (+ j 30))))))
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