;# benchmarks/large_multimod_ir/ir_tmpl_scalar.tl - Constant folding, algebraic & strength-reduction stage macro.
(module ir_tmpl_scalar)

(import stdlib.comptime)

(defmacro (make-scalar-stage
  [tag : Expr]
  [stage-id : Expr]
  [local-idx : Expr]
  [salt : Expr]) : Module
  (let
    [tag-str : String
      (match tag
        [(Expr.Var s) s]
        [_ (comptime.comptime-error "ir_tmpl_scalar: expected tag identifier")])]
    [mod-name : Expr
      (comptime.expr-var
        (comptime.string-append "large_multimod_ir.scalar." tag-str))]
    `(begin
      (module ,mod-name)
      (import ir_types)
      (import ir_access)
      (import ir_buf)
      (define (leaf-a [op : i64] [a : i64] [b : i64]) : i64
        (let
          [x : i64 (bit-xor (+ op ,salt) (+ (bit-and a 1023) (bit-and b 1023)))]
          [y : i64 (+ (* (bit-and x 2047) 21) (shl (bit-and op 15) 3))]
          [z : i64 (bit-xor y (+ ,stage-id ,local-idx))]
          [w : i64 (+ (* (bit-and z 2047) 13) (bit-and a 511))]
          [r : i64 (bit-xor w (shl (bit-and b 31) 4))]
          (+ (bit-and r 65535) (bit-and x 255))))
      (define (leaf-b [aux : i64] [width : i64] [fl : i64]) : i64
        (let
          [x : i64
            (bit-xor (+ (bit-and aux 2047) ,salt) (shl (bit-and width 127) 2))]
          [y : i64 (+ (* (bit-and x 2047) 17) (bit-and fl 127))]
          [z : i64 (bit-xor y (shl (bit-and fl 15) 5))]
          [w : i64 (+ (* (bit-and z 2047) 19) ,stage-id)]
          [r : i64 (bit-xor w (+ ,local-idx (bit-and width 63)))]
          (+ (bit-and r 65535) (bit-and y 255))))
      (define (leaf-c [sc : i64] [depth : i64] [uses : i64]) : i64
        (let
          [p : i64 (+ (* (bit-and sc 127) 13) (* (bit-and depth 15) 19))]
          [q : i64 (bit-xor (+ p ,salt) (+ (bit-and uses 255) ,local-idx))]
          [r : i64 (+ (* (bit-and q 2047) 11) ,stage-id)]
          [s : i64 (bit-xor r (shl (bit-and depth 15) 4))]
          [t : i64 (+ (* (bit-and s 2047) 7) (bit-and sc 255))]
          (+ (bit-and t 65535) (bit-and p 127))))
      (define (leaf-d [lhs : i64] [rhs : i64] [id : i64]) : i64
        (let
          [x : i64 (bit-xor (+ lhs ,salt) (shl (bit-and id 255) 2))]
          [y : i64 (+ (* (bit-and x 2047) 27) (bit-and rhs 511))]
          [z : i64 (bit-xor y (+ ,stage-id (bit-and lhs 63)))]
          [w : i64 (+ (* (bit-and z 2047) 17) (bit-and id 511))]
          [r : i64 (bit-xor w (+ ,local-idx (bit-and rhs 127)))]
          (+ (bit-and r 65535) (bit-and x 127))))
      (define (leaf-e [cost : i64] [lat : i64] [ty : i64]) : i64
        (let
          [u : i64 (bit-xor (+ cost ,salt) (* (bit-and lat 31) 7))]
          [v : i64 (+ (* (bit-and u 2047) 15) (shl (bit-and ty 7) 4))]
          [w : i64 (bit-xor v (+ ,local-idx ,stage-id))]
          [x : i64 (+ (* (bit-and w 2047) 23) (bit-and cost 255))]
          [y : i64 (bit-xor x (shl (bit-and lat 15) 3))]
          (+ (bit-and y 65535) (bit-and u 255))))
      (define (leaf-f [prio : i64] [mark : i64] [cnt : i64]) : i64
        (let
          [s : i64 (bit-xor (+ prio ,salt) (+ mark ,local-idx))]
          [t : i64 (+ (* (bit-and s 2047) 23) (bit-and cnt 511))]
          [u : i64 (bit-xor t (shl (bit-and mark 31) 2))]
          [v : i64 (+ (* (bit-and u 2047) 13) ,stage-id)]
          [w : i64 (bit-xor v (bit-and prio 255))]
          (+ (bit-and w 65535) (bit-and t 127))))
      (define (leaf-g [folded : i64] [gk : u64] [sc : i64]) : i64
        (let
          [a : i64
            (bit-xor
              (+ (bit-and folded 2047) ,salt)
              (cast (bit-and gk 2047) : i64))]
          [b : i64 (+ (* (bit-and a 2047) 29) (bit-and sc 511))]
          [c : i64 (bit-xor b (+ ,stage-id ,local-idx))]
          [d : i64
            (+ (* (bit-and c 2047) 11) (cast (bit-and (shr gk 10) 511) : i64))]
          [e : i64 (bit-xor d (bit-and folded 255))]
          (+ (bit-and e 65535) (bit-and c 127))))
      (define (leaf-h [dig : u64] [bmw : u64] [idx : i64]) : i64
        (let
          [a : i64 (bit-xor (cast (bit-and dig 4095) : i64) (+ ,salt idx))]
          [b : i64 (+ (* (bit-and a 2047) 19) (cast (bit-and bmw 1023) : i64))]
          [c : i64 (bit-xor b (cast (bit-and (shr dig 11) 1023) : i64))]
          [d : i64 (+ (* (bit-and c 2047) 23) ,stage-id)]
          [e : i64 (bit-xor d (+ ,local-idx (bit-and idx 127)))]
          (+ (bit-and e 65535) (bit-and d 255))))
      (define (post-a [folded : i64] [ilen : i64] [h : u64]) : u64
        (let
          [x : u64 (bit-xor h (cast (+ folded ,salt) : u64))]
          [y : u64 (* (bit-xor x (shl (cast ilen : u64) 7)) 0x94d049bb133111eb)]
          [z : u64 (bit-xor y (shr y 31))]
          [w : u64
            (* (bit-xor z (cast (+ ,stage-id 17) : u64)) 0x9e3779b97f4a7c15)]
          (bit-xor w (shr w 29))))
      (define (post-b [str-cnt : i64] [wlen : i64] [h : u64]) : u64
        (let
          [x : u64 (bit-xor h (cast (+ str-cnt ,local-idx) : u64))]
          [y : u64 (* (bit-xor x (shl (cast wlen : u64) 9)) 0x517cc1b727220a95)]
          [z : u64 (bit-xor y (shr y 27))]
          [w : u64 (* (bit-xor z (cast (+ ,salt 31) : u64)) 0xbf58476d1ce4e5b9)]
          (bit-xor w (shr w 31))))
      ;; Acyclic constant-folding handler
      (define (dispatch-a!
        [m : (&mut m ir_buf.IrModule)]
        [idx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 256))
        (let
          [isl (ir_buf.ir-instr-view-mut (&mut m.instrs))]
          [tsl (ir_buf.ir-type-view (& m.types))]
          [cword : i64 (ir_access.ir-instr-cost-word (& (array-ref isl idx)))]
          [dig : u64 (ir_access.ir-instr-digest (& (array-ref isl idx)))]
          [ty : i32 (array-ref isl idx).ty]
          [op : i32 (array-ref isl idx).op]
          [fl : u32 (array-ref isl idx).flags]
          [lhs : i32 (array-ref isl idx).lhs]
          [rhs : i32 (array-ref isl idx).rhs]
          [width : i32 (array-ref tsl (cast ty : i64)).width-bits]
          [pure? : bool (ir_access.ir-op-is-pure? op fl)]
          (when
            (and pure? (>= lhs 0) (>= rhs 0))
            (let
              [l-fl : u32 (array-ref isl (cast lhs : i64)).flags]
              [r-fl : u32 (array-ref isl (cast rhs : i64)).flags]
              [l-aux : i64 (array-ref isl (cast lhs : i64)).aux]
              [r-aux : i64 (array-ref isl (cast rhs : i64)).aux]
              [folded : i64 (ir_access.ir-fold-alu op l-aux r-aux width)]
              (when
                (and
                  (!= (bit-and l-fl ir_types.flag-const-val) 0)
                  (!= (bit-and r-fl ir_types.flag-const-val) 0))
                (set! (array-ref isl idx).aux folded)
                (set!
                  (array-ref isl idx).flags
                  (bit-or (array-ref isl idx).flags ir_types.flag-const-val))
                (set! m.stats.instrs-folded (+ m.stats.instrs-folded 1)))
              (set!
                acc.hash
                (ir_access.ir-fnv-mix
                  acc.hash
                  (bit-xor dig (cast folded : u64))))))
          (let
            [s : i64
              (+
                (leaf-a
                  (cast (array-ref isl idx).op : i64)
                  (array-ref isl idx).aux
                  cword)
                (leaf-b
                  (array-ref isl idx).aux
                  (cast width : i64)
                  (cast (array-ref isl idx).flags : i64)))]
            (set! acc.work (+ acc.work (bit-and s 63))))))
      ;; Acyclic algebraic & strength-reduction handler
      (define (dispatch-b!
        [m : (&mut m ir_buf.IrModule)]
        [idx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 512))
        (let
          [isl (ir_buf.ir-instr-view-mut (&mut m.instrs))]
          [bsl (ir_buf.ir-block-view (& m.blocks))]
          [inst (&mut (array-ref isl idx))]
          [depth : i32 (array-ref bsl (cast inst.block : i64)).loop-depth]
          [sc : i32 (ir_access.ir-strength-score inst.op inst.aux depth)]
          [gk : u64 (ir_access.ir-instr-gvn-key inst)]
          (when
            (and
              (= inst.op ir_types.op-mul)
              (= (bit-and inst.flags ir_types.flag-strength) 0))
            (let
              [sh : i64
                (cond
                  [(= inst.aux 2) 1]
                  [(= inst.aux 4) 2]
                  [(= inst.aux 8) 3]
                  [else 0])]
              (when
                (> sh 0)
                (set! inst.op ir_types.op-shl)
                (set! inst.aux sh)
                (set! inst.flags (bit-or inst.flags ir_types.flag-strength))
                (set! inst.cost 1)
                (set! m.stats.instrs-strength (+ m.stats.instrs-strength 1)))))
          (when
            (and
              (= inst.lhs inst.rhs)
              (>= inst.lhs 0)
              (or (= inst.op ir_types.op-xor) (= inst.op ir_types.op-sub)))
            (set! inst.aux 0)
            (set! inst.flags (bit-or inst.flags ir_types.flag-const-val))
            (set! m.stats.instrs-folded (+ m.stats.instrs-folded 1)))
          (let
            [v : i64
              (+
                (leaf-c
                  (cast sc : i64)
                  (cast depth : i64)
                  (cast inst.use-count : i64))
                (leaf-d
                  (cast inst.lhs : i64)
                  (cast inst.rhs : i64)
                  (cast inst.id : i64)))]
            (set!
              acc.hash
              (ir_access.ir-fnv-mix acc.hash (bit-xor gk (cast v : u64))))
            (set! acc.work (+ acc.work (bit-and v 63))))))
      ;; Acyclic dead-instruction / cost-pruning handler
      (define (dispatch-c!
        [m : (&mut m ir_buf.IrModule)]
        [idx : i64]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 1024))
        (let
          [ilen : i64 m.instrs.len]
          [isl (ir_buf.ir-instr-view-mut (&mut m.instrs))]
          [inst (&mut (array-ref isl idx))]
          [pure? : bool (ir_access.ir-op-is-pure? inst.op inst.flags)]
          [lat : i32 (ir_access.ir-mir-latency inst.op inst.ty inst.flags)]
          [cw : i64 (ir_access.ir-instr-cost-word inst)]
          (when
            (and pure? (= inst.use-count 0) (> inst.cost 1))
            (set! inst.cost (- inst.cost 1))
            (set! m.stats.instrs-dce (+ m.stats.instrs-dce 1)))
          (let
            [v : i64
              (leaf-e
                (cast inst.cost : i64)
                (cast lat : i64)
                (cast inst.ty : i64))]
            (set!
              acc.hash
              (ir_access.ir-fnv-mix
                acc.hash
                (bit-xor (cast cw : u64) (cast v : u64))))
            (set! acc.work (+ acc.work (bit-and v 31))))
          (when
            (and
              (< m.work.len (* ilen 2))
              (= (bit-and idx 15) (bit-and ,local-idx 15)))
            (let
              [wi : ir_types.IrWorkItem
                (ir_types.IrWorkItem
                  inst.id
                  inst.block
                  (cast (bit-and cw 511) : i32)
                  2)]
              [_p : i64 (ir_buf.ir-work-buf-push! (&mut m.work) wi)]
              unit))))
      ;; Acyclic worklist item evaluator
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
              [dig : u64 (ir_access.ir-instr-digest inst)]
              [gk : u64 (ir_access.ir-instr-gvn-key inst)]
              [v : i64
                (leaf-f
                  (cast wi.priority : i64)
                  (cast inst.stage-mark : i64)
                  (cast inst.use-count : i64))]
              (set!
                acc.hash
                (ir_access.ir-fnv-mix
                  acc.hash
                  (bit-xor (bit-xor dig gk) (cast v : u64))))
              (set! acc.work (+ acc.work (bit-and v 63)))))))
      ;; Acyclic scalar folding & peephole audit handler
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
          [fv : i64
            (ir_access.ir-fold-alu inst.op inst.aux (+ cw 3) td.width-bits)]
          [sc : i32
            (ir_access.ir-strength-score inst.op inst.aux blk.loop-depth)]
          [g0 : i64 (leaf-g fv gk (cast sc : i64))]
          [h0 : i64 (leaf-h dig bmw idx)]
          [comb : u64
            (bit-xor
              (bit-xor gk dig)
              (bit-xor bmw (bit-xor tlw (cast (+ g0 (+ h0 pw)) : u64))))]
          (set! acc.hash (ir_access.ir-fnv-mix acc.hash comb))
          (set! acc.work (+ acc.work (bit-and (+ g0 h0) 63)))
          (when
            (and
              (< m.work.len (* ilen 2))
              (= (bit-and (+ idx ,local-idx) 31) 1))
            (let
              [wi : ir_types.IrWorkItem
                (ir_types.IrWorkItem
                  inst.id
                  inst.block
                  (cast (bit-and (+ g0 h0) 1023) : i32)
                  2)]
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
              [inst (& (array-ref isl i))]
              [cw : i64 (ir_access.ir-instr-cost-word inst)]
              [gk : u64 (ir_access.ir-instr-gvn-key inst)]
              [dig : u64 (ir_access.ir-instr-digest inst)]
              [bmw : u64
                (ir_access.ir-block-metric-word
                  (& (array-ref bsl (cast inst.block : i64))))]
              [s0 : i64 (leaf-a (cast inst.op : i64) inst.aux cw)]
              [s1 : i64 (leaf-b inst.aux 64 (cast inst.flags : i64))]
              [s2 : i64
                (leaf-c (cast inst.cost : i64) 1 (cast inst.use-count : i64))]
              [s3 : i64
                (leaf-d
                  (cast inst.lhs : i64)
                  (cast inst.rhs : i64)
                  (cast inst.id : i64))]
              [s4 : i64
                (leaf-e
                  (cast inst.cost : i64)
                  (cast inst.op : i64)
                  (cast inst.ty : i64))]
              [s5 : i64
                (leaf-f (+ s0 s1) (cast inst.stage-mark : i64) (+ s2 s3))]
              [s6 : i64 (leaf-g cw gk (cast inst.cost : i64))]
              [s7 : i64 (leaf-h dig bmw i)]
              (set! acc.mask (bit-or acc.mask 196671))
              (set! sum (+ sum (bit-and (+ s4 (+ s5 (+ s6 s7))) 255))))
            (dispatch-a! m i acc)
            (dispatch-b! m i acc)
            (set! i (+ i 30)))
          (when
            (> ilen 0)
            (set! acc.mask (bit-or acc.mask 64))
            (set! acc.hash (post-a sum ilen acc.hash)))))
      (define (sweep-b!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 8192))
        (let
          [ilen : i64 m.instrs.len]
          [wlen : i64 m.work.len]
          [sum : i64 0]
          [i : i64
            (if (< ,local-idx ilen)
              ,local-idx
              0)]
          (while (< i ilen)
            (dispatch-c! m i acc)
            (set! sum (+ sum 1))
            (set! i (+ i 30)))
          (let
            [w : i64
              (if (< ,local-idx wlen)
                ,local-idx
                0)]
            (while (< w wlen)
              (dispatch-d! m w acc)
              (set! w (+ w 30))))
          (when
            (> ilen 0)
            (set! acc.mask (bit-or acc.mask 128))
            (set! acc.hash (post-b sum wlen acc.hash)))))
      (define (sweep-c!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 16384))
        (let
          [blen : i64 m.blocks.len]
          [bsl (ir_buf.ir-block-view (& m.blocks))]
          [isl (ir_buf.ir-instr-view (& m.instrs))]
          [b : i64
            (if (< ,local-idx blen)
              ,local-idx
              0)]
          (while (< b blen)
            (let
              [blk (& (array-ref bsl b))]
              [bmw : u64 (ir_access.ir-block-metric-word blk)]
              [st : i64 (cast blk.start-idx : i64)]
              [dig : u64
                (if (< st m.instrs.len)
                  (ir_access.ir-instr-digest (& (array-ref isl st)))
                  0)]
              (set! acc.hash (ir_access.ir-fnv-mix acc.hash (bit-xor bmw dig)))
              (set! acc.work (+ acc.work (cast (bit-and bmw 15) : i64))))
            (set! b (+ b 30)))))
      (define (sweep-d!
        [m : (&mut m ir_buf.IrModule)]
        [acc : (&mut acc ir_types.StageAcc)]) : unit
        (set! acc.mask (bit-or acc.mask 524288))
        (let
          [ilen : i64 m.instrs.len]
          [vlen : i64 m.vregs.len]
          [i : i64 ,local-idx]
          (while (< i ilen)
            (dispatch-e! m i acc)
            (set! i (+ i 30)))
          (let
            [vsl (ir_buf.ir-vreg-view (& m.vregs))]
            [v : i64
              (if (< ,local-idx vlen)
                ,local-idx
                0)]
            (while (< v vlen)
              (let
                [vr (& (array-ref vsl v))]
                [pw : i64 (ir_access.ir-vreg-priority-word vr)]
                [sc : i64
                  (leaf-g
                    pw
                    (cast (cast vr.def-instr : i64) : u64)
                    (cast vr.use-count : i64))]
                (set!
                  acc.hash
                  (ir_access.ir-fnv-mix
                    acc.hash
                    (bit-xor (cast pw : u64) (cast sc : u64))))
                (set! acc.work (+ acc.work (bit-and sc 31))))
              (set! v (+ v 30))))))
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