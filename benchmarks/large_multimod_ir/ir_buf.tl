;# benchmarks/large_multimod_ir/ir_buf.tl - Growable typed IR buffers with cold-tail grow-guards.
(module ir_buf)

(import ir_types)
(import stdlib.vector)
(import (vector.vector ir_types.IrTypeDesc core) as typevec)
(import (vector.vector ir_types.IrInstr core) as instrvec)
(import (vector.vector ir_types.IrBlock core) as blockvec)
(import (vector.vector ir_types.IrVreg core) as vregvec)
(import (vector.vector ir_types.IrEdge core) as edgevec)
(import (vector.vector ir_types.IrMirOp core) as mirvec)
(import (vector.vector ir_types.IrWorkItem core) as workvec)
(import (vector.vector ir_types.IrGvnEntry core) as gvnvec)
(import (vector.vector i64 core) as i64vec)

(defstruct IrTypeBuf
  (data typevec.Vec)
  (len i64)
  (cap i64)
  (grow-count i64))

(defstruct IrInstrBuf
  (data instrvec.Vec)
  (len i64)
  (cap i64)
  (grow-count i64))

(defstruct IrBlockBuf
  (data blockvec.Vec)
  (len i64)
  (cap i64)
  (grow-count i64))

(defstruct IrVregBuf
  (data vregvec.Vec)
  (len i64)
  (cap i64)
  (grow-count i64))

(defstruct IrEdgeBuf
  (data edgevec.Vec)
  (len i64)
  (cap i64)
  (grow-count i64))

(defstruct IrMirBuf
  (data mirvec.Vec)
  (len i64)
  (cap i64)
  (grow-count i64))

(defstruct IrWorkBuf
  (data workvec.Vec)
  (len i64)
  (cap i64)
  (grow-count i64))

(defstruct IrGvnTable
  (slots gvnvec.Vec)
  (len i64)
  (cap i64)
  (epoch i32)
  (rehash-count i64))

(defstruct IrI64Buf
  (data i64vec.Vec)
  (len i64)
  (cap i64)
  (grow-count i64))

(defstruct IrModule
  (types IrTypeBuf)
  (instrs IrInstrBuf)
  (blocks IrBlockBuf)
  (vregs IrVregBuf)
  (edges IrEdgeBuf)
  (mir IrMirBuf)
  (work IrWorkBuf)
  (gvn IrGvnTable)
  (doms IrI64Buf)
  (stage-hits IrI64Buf)
  (stage-fn-masks IrI64Buf)
  (stats ir_types.IrStats))

(define (ir-type-buf-new [init-cap : i64]) : IrTypeBuf
  (let
    [v : typevec.Vec (typevec.with-capacity init-cap)]
    [i : i64 0]
    (while (< i init-cap)
      (typevec.push-ref! (&mut v) (ir_types.make-empty-type-desc))
      (set! i (+ i 1)))
    (IrTypeBuf v 0 init-cap 0)))

(define (ir-type-buf-grow! [buf : (&mut buf IrTypeBuf)]) : unit
  (let
    [old-cap : i64 buf.cap]
    [new-cap : i64
      (if (<= old-cap 0)
        8
        (* old-cap 2))]
    [i : i64 old-cap]
    (while (< i new-cap)
      (typevec.push-ref! (&mut buf.data) (ir_types.make-empty-type-desc))
      (set! i (+ i 1)))
    (set! buf.cap new-cap)
    (set! buf.grow-count (+ buf.grow-count 1))))

(define (ir-type-buf-push!
  [buf : (&mut buf IrTypeBuf)]
  [td : ir_types.IrTypeDesc]) : i64
  (when (>= buf.len buf.cap) (ir-type-buf-grow! buf))
  (let
    [idx : i64 buf.len]
    [sl (typevec.view-mut (&mut buf.data))]
    (set! (array-ref sl idx) td)
    (set! buf.len (+ idx 1))
    idx))

(define (ir-type-view [buf : (& r IrTypeBuf)]) : (&
    r
    (Slice ir_types.IrTypeDesc))
  (typevec.view (& buf.data)))

(define (ir-instr-buf-new [init-cap : i64]) : IrInstrBuf
  (let
    [v : instrvec.Vec (instrvec.with-capacity init-cap)]
    [i : i64 0]
    (while (< i init-cap)
      (instrvec.push-ref! (&mut v) (ir_types.make-empty-instr))
      (set! i (+ i 1)))
    (IrInstrBuf v 0 init-cap 0)))

(define (ir-instr-buf-grow! [buf : (&mut buf IrInstrBuf)]) : unit
  (let
    [old-cap : i64 buf.cap]
    [new-cap : i64
      (if (<= old-cap 0)
        32
        (* old-cap 2))]
    [i : i64 old-cap]
    (while (< i new-cap)
      (instrvec.push-ref! (&mut buf.data) (ir_types.make-empty-instr))
      (set! i (+ i 1)))
    (set! buf.cap new-cap)
    (set! buf.grow-count (+ buf.grow-count 1))))

(define (ir-instr-buf-push!
  [buf : (&mut buf IrInstrBuf)]
  [inst : ir_types.IrInstr]) : i64
  (when (>= buf.len buf.cap) (ir-instr-buf-grow! buf))
  (let
    [idx : i64 buf.len]
    [sl (instrvec.view-mut (&mut buf.data))]
    (set! (array-ref sl idx) inst)
    (set! buf.len (+ idx 1))
    idx))

(define (ir-instr-view [buf : (& r IrInstrBuf)]) : (&
    r
    (Slice ir_types.IrInstr))
  (instrvec.view (& buf.data)))

(define (ir-instr-view-mut [buf : (&mut r IrInstrBuf)]) : (&mut
    r
    (Slice ir_types.IrInstr))
  (instrvec.view-mut (&mut buf.data)))

(define (ir-block-buf-new [init-cap : i64]) : IrBlockBuf
  (let
    [v : blockvec.Vec (blockvec.with-capacity init-cap)]
    [i : i64 0]
    (while (< i init-cap)
      (blockvec.push-ref! (&mut v) (ir_types.make-empty-block))
      (set! i (+ i 1)))
    (IrBlockBuf v 0 init-cap 0)))

(define (ir-block-buf-grow! [buf : (&mut buf IrBlockBuf)]) : unit
  (let
    [old-cap : i64 buf.cap]
    [new-cap : i64
      (if (<= old-cap 0)
        16
        (* old-cap 2))]
    [i : i64 old-cap]
    (while (< i new-cap)
      (blockvec.push-ref! (&mut buf.data) (ir_types.make-empty-block))
      (set! i (+ i 1)))
    (set! buf.cap new-cap)
    (set! buf.grow-count (+ buf.grow-count 1))))

(define (ir-block-buf-push!
  [buf : (&mut buf IrBlockBuf)]
  [blk : ir_types.IrBlock]) : i64
  (when (>= buf.len buf.cap) (ir-block-buf-grow! buf))
  (let
    [idx : i64 buf.len]
    [sl (blockvec.view-mut (&mut buf.data))]
    (set! (array-ref sl idx) blk)
    (set! buf.len (+ idx 1))
    idx))

(define (ir-block-view [buf : (& r IrBlockBuf)]) : (&
    r
    (Slice ir_types.IrBlock))
  (blockvec.view (& buf.data)))

(define (ir-block-view-mut [buf : (&mut r IrBlockBuf)]) : (&mut
    r
    (Slice ir_types.IrBlock))
  (blockvec.view-mut (&mut buf.data)))

(define (ir-vreg-buf-new [init-cap : i64]) : IrVregBuf
  (let
    [v : vregvec.Vec (vregvec.with-capacity init-cap)]
    [i : i64 0]
    (while (< i init-cap)
      (vregvec.push-ref! (&mut v) (ir_types.make-empty-vreg))
      (set! i (+ i 1)))
    (IrVregBuf v 0 init-cap 0)))

(define (ir-vreg-buf-grow! [buf : (&mut buf IrVregBuf)]) : unit
  (let
    [old-cap : i64 buf.cap]
    [new-cap : i64
      (if (<= old-cap 0)
        32
        (* old-cap 2))]
    [i : i64 old-cap]
    (while (< i new-cap)
      (vregvec.push-ref! (&mut buf.data) (ir_types.make-empty-vreg))
      (set! i (+ i 1)))
    (set! buf.cap new-cap)
    (set! buf.grow-count (+ buf.grow-count 1))))

(define (ir-vreg-buf-push! [buf : (&mut buf IrVregBuf)] [vr : ir_types.IrVreg]) : i64
  (when (>= buf.len buf.cap) (ir-vreg-buf-grow! buf))
  (let
    [idx : i64 buf.len]
    [sl (vregvec.view-mut (&mut buf.data))]
    (set! (array-ref sl idx) vr)
    (set! buf.len (+ idx 1))
    idx))

(define (ir-vreg-view [buf : (& r IrVregBuf)]) : (& r (Slice ir_types.IrVreg))
  (vregvec.view (& buf.data)))

(define (ir-vreg-view-mut [buf : (&mut r IrVregBuf)]) : (&mut
    r
    (Slice ir_types.IrVreg))
  (vregvec.view-mut (&mut buf.data)))

(define (ir-edge-buf-new [init-cap : i64]) : IrEdgeBuf
  (let
    [v : edgevec.Vec (edgevec.with-capacity init-cap)]
    [i : i64 0]
    (while (< i init-cap)
      (edgevec.push-ref! (&mut v) (ir_types.make-empty-edge))
      (set! i (+ i 1)))
    (IrEdgeBuf v 0 init-cap 0)))

(define (ir-edge-buf-grow! [buf : (&mut buf IrEdgeBuf)]) : unit
  (let
    [old-cap : i64 buf.cap]
    [new-cap : i64
      (if (<= old-cap 0)
        32
        (* old-cap 2))]
    [i : i64 old-cap]
    (while (< i new-cap)
      (edgevec.push-ref! (&mut buf.data) (ir_types.make-empty-edge))
      (set! i (+ i 1)))
    (set! buf.cap new-cap)
    (set! buf.grow-count (+ buf.grow-count 1))))

(define (ir-edge-buf-push! [buf : (&mut buf IrEdgeBuf)] [e : ir_types.IrEdge]) : i64
  (when (>= buf.len buf.cap) (ir-edge-buf-grow! buf))
  (let
    [idx : i64 buf.len]
    [sl (edgevec.view-mut (&mut buf.data))]
    (set! (array-ref sl idx) e)
    (set! buf.len (+ idx 1))
    idx))

(define (ir-edge-view [buf : (& r IrEdgeBuf)]) : (& r (Slice ir_types.IrEdge))
  (edgevec.view (& buf.data)))

(define (ir-edge-view-mut [buf : (&mut r IrEdgeBuf)]) : (&mut
    r
    (Slice ir_types.IrEdge))
  (edgevec.view-mut (&mut buf.data)))

(define (ir-mir-buf-new [init-cap : i64]) : IrMirBuf
  (let
    [v : mirvec.Vec (mirvec.with-capacity init-cap)]
    [i : i64 0]
    (while (< i init-cap)
      (mirvec.push-ref! (&mut v) (ir_types.make-empty-mir-op))
      (set! i (+ i 1)))
    (IrMirBuf v 0 init-cap 0)))

(define (ir-mir-buf-grow! [buf : (&mut buf IrMirBuf)]) : unit
  (let
    [old-cap : i64 buf.cap]
    [new-cap : i64
      (if (<= old-cap 0)
        32
        (* old-cap 2))]
    [i : i64 old-cap]
    (while (< i new-cap)
      (mirvec.push-ref! (&mut buf.data) (ir_types.make-empty-mir-op))
      (set! i (+ i 1)))
    (set! buf.cap new-cap)
    (set! buf.grow-count (+ buf.grow-count 1))))

(define (ir-mir-buf-push! [buf : (&mut buf IrMirBuf)] [mop : ir_types.IrMirOp]) : i64
  (when (>= buf.len buf.cap) (ir-mir-buf-grow! buf))
  (let
    [idx : i64 buf.len]
    [sl (mirvec.view-mut (&mut buf.data))]
    (set! (array-ref sl idx) mop)
    (set! buf.len (+ idx 1))
    idx))

(define (ir-mir-view [buf : (& r IrMirBuf)]) : (& r (Slice ir_types.IrMirOp))
  (mirvec.view (& buf.data)))

(define (ir-mir-view-mut [buf : (&mut r IrMirBuf)]) : (&mut
    r
    (Slice ir_types.IrMirOp))
  (mirvec.view-mut (&mut buf.data)))

(define (ir-work-buf-new [init-cap : i64]) : IrWorkBuf
  (let
    [v : workvec.Vec (workvec.with-capacity init-cap)]
    [i : i64 0]
    (while (< i init-cap)
      (workvec.push-ref! (&mut v) (ir_types.make-empty-work-item))
      (set! i (+ i 1)))
    (IrWorkBuf v 0 init-cap 0)))

(define (ir-work-buf-grow! [buf : (&mut buf IrWorkBuf)]) : unit
  (let
    [old-cap : i64 buf.cap]
    [new-cap : i64
      (if (<= old-cap 0)
        32
        (* old-cap 2))]
    [i : i64 old-cap]
    (while (< i new-cap)
      (workvec.push-ref! (&mut buf.data) (ir_types.make-empty-work-item))
      (set! i (+ i 1)))
    (set! buf.cap new-cap)
    (set! buf.grow-count (+ buf.grow-count 1))))

(define (ir-work-buf-push!
  [buf : (&mut buf IrWorkBuf)]
  [item : ir_types.IrWorkItem]) : i64
  (when (>= buf.len buf.cap) (ir-work-buf-grow! buf))
  (let
    [idx : i64 buf.len]
    [sl (workvec.view-mut (&mut buf.data))]
    (set! (array-ref sl idx) item)
    (set! buf.len (+ idx 1))
    idx))

(define (ir-work-view [buf : (& r IrWorkBuf)]) : (&
    r
    (Slice ir_types.IrWorkItem))
  (workvec.view (& buf.data)))

(define (ir-work-view-mut [buf : (&mut r IrWorkBuf)]) : (&mut
    r
    (Slice ir_types.IrWorkItem))
  (workvec.view-mut (&mut buf.data)))

(define (ir-i64-buf-new [init-cap : i64]) : IrI64Buf
  (let
    [v : i64vec.Vec (i64vec.with-capacity init-cap)]
    [i : i64 0]
    (while (< i init-cap)
      (i64vec.push-ref! (&mut v) 0)
      (set! i (+ i 1)))
    (IrI64Buf v 0 init-cap 0)))

(define (ir-i64-buf-grow! [buf : (&mut buf IrI64Buf)]) : unit
  (let
    [old-cap : i64 buf.cap]
    [new-cap : i64
      (if (<= old-cap 0)
        32
        (* old-cap 2))]
    [i : i64 old-cap]
    (while (< i new-cap)
      (i64vec.push-ref! (&mut buf.data) 0)
      (set! i (+ i 1)))
    (set! buf.cap new-cap)
    (set! buf.grow-count (+ buf.grow-count 1))))

(define (ir-i64-buf-push! [buf : (&mut buf IrI64Buf)] [val : i64]) : i64
  (when (>= buf.len buf.cap) (ir-i64-buf-grow! buf))
  (let
    [idx : i64 buf.len]
    [sl (i64vec.view-mut (&mut buf.data))]
    (set! (array-ref sl idx) val)
    (set! buf.len (+ idx 1))
    idx))

(define (ir-i64-view [buf : (& r IrI64Buf)]) : (& r (Slice i64))
  (i64vec.view (& buf.data)))

(define (ir-i64-view-mut [buf : (&mut r IrI64Buf)]) : (&mut r (Slice i64))
  (i64vec.view-mut (&mut buf.data)))

(define (ir-gvn-table-new [init-cap : i64]) : IrGvnTable
  (let
    [v : gvnvec.Vec (gvnvec.with-capacity init-cap)]
    [i : i64 0]
    (while (< i init-cap)
      (gvnvec.push-ref! (&mut v) (ir_types.make-empty-gvn-entry))
      (set! i (+ i 1)))
    (IrGvnTable v 0 init-cap 1 0)))

(define (ir-gvn-rehash-copy!
  [old-sl : (& old-sl (Slice ir_types.IrGvnEntry))]
  [new-sl : (&mut new-sl (Slice ir_types.IrGvnEntry))]
  [old-cap : i64]
  [new-cap : i64]
  [new-mask : u64]
  [cur-epoch : i32]) : unit
  (let
    [k : i64 0]
    (while (< k old-cap)
      (let
        [e : ir_types.IrGvnEntry (array-ref old-sl k)]
        (when
          (= e.epoch cur-epoch)
          (let
            [pos : i64 (cast (bit-and e.key new-mask) : i64)]
            [step : i64 0]
            (while (< step new-cap)
              (if (!= (array-ref new-sl pos).epoch cur-epoch)
                (begin
                  (set! (array-ref new-sl pos) e)
                  (break))
                (begin
                  (set!
                    pos
                    (cast (bit-and (cast (+ pos 1) : u64) new-mask) : i64))
                  (set! step (+ step 1))))))))
      (set! k (+ k 1)))))

(define (ir-gvn-rehash! [tab : (&mut tab IrGvnTable)]) : unit
  (let
    [old-cap : i64 tab.cap]
    [new-cap : i64 (* old-cap 2)]
    [new-mask : u64 (cast (- new-cap 1) : u64)]
    [cur-epoch : i32 tab.epoch]
    [nv : gvnvec.Vec (gvnvec.with-capacity new-cap)]
    [i : i64 0]
    (while (< i new-cap)
      (gvnvec.push-ref! (&mut nv) (ir_types.make-empty-gvn-entry))
      (set! i (+ i 1)))
    (ir-gvn-rehash-copy!
      (gvnvec.view (& tab.slots))
      (gvnvec.view-mut (&mut nv))
      old-cap
      new-cap
      new-mask
      cur-epoch)
    (set! tab.slots nv)
    (set! tab.cap new-cap)
    (set! tab.rehash-count (+ tab.rehash-count 1))))

(define (ir-gvn-insert!
  [tab : (&mut tab IrGvnTable)]
  [key : u64]
  [instr-id : i32]) : i32
  (when (>= (* (+ tab.len 1) 10) (* tab.cap 7)) (ir-gvn-rehash! tab))
  (let
    [mask : u64 (cast (- tab.cap 1) : u64)]
    [pos : i64 (cast (bit-and key mask) : i64)]
    [ep : i32 tab.epoch]
    [sl (gvnvec.view-mut (&mut tab.slots))]
    [step : i64 0]
    (while (< step tab.cap)
      (let
        [ent (&mut (array-ref sl pos))]
        (if (!= ent.epoch ep)
          (begin
            (set! ent.key key)
            (set! ent.instr-id instr-id)
            (set! ent.epoch ep)
            (set! ent.hits 1)
            (set! tab.len (+ tab.len 1))
            (return instr-id))
          (if (= ent.key key)
            (begin
              (set! ent.hits (+ ent.hits 1))
              (return ent.instr-id))
            (begin
              (set! pos (cast (bit-and (cast (+ pos 1) : u64) mask) : i64))
              (set! step (+ step 1)))))))
    instr-id))

(define (ir-gvn-reset-epoch! [tab : (&mut tab IrGvnTable)]) : unit
  (set! tab.epoch (+ tab.epoch 1))
  (set! tab.len 0))

(define (ir-module-new) : IrModule
  (let
    [hits : IrI64Buf (ir-i64-buf-new 32)]
    [masks : IrI64Buf (ir-i64-buf-new 32)]
    [i : i64 0]
    (while (< i ir_types.ir-stage-count)
      (let
        [_h : i64 (ir-i64-buf-push! (&mut hits) 0)]
        [_m : i64 (ir-i64-buf-push! (&mut masks) 0)]
        unit)
      (set! i (+ i 1)))
    (IrModule
      (ir-type-buf-new 4)
      (ir-instr-buf-new 32)
      (ir-block-buf-new 16)
      (ir-vreg-buf-new 32)
      (ir-edge-buf-new 32)
      (ir-mir-buf-new 32)
      (ir-work-buf-new 32)
      (ir-gvn-table-new 64)
      (ir-i64-buf-new 16)
      hits
      masks
      (ir_types.make-empty-stats))))

(define (ir-module-reset-for-round! [m : (&mut m IrModule)]) : unit
  (set! m.types.len 0)
  (set! m.instrs.len 0)
  (set! m.blocks.len 0)
  (set! m.vregs.len 0)
  (set! m.edges.len 0)
  (set! m.mir.len 0)
  (set! m.work.len 0)
  (set! m.doms.len 0)
  (ir-gvn-reset-epoch! (&mut m.gvn)))

(define (ir-record-stage-exec!
  [m : (&mut m IrModule)]
  [stage-id : i64]
  [fn-mask : i64]) : unit
  (let
    [hsl (ir-i64-view-mut (&mut m.stage-hits))]
    [msl (ir-i64-view-mut (&mut m.stage-fn-masks))]
    (set! (array-ref hsl stage-id) (+ (array-ref hsl stage-id) 1))
    (set! (array-ref msl stage-id) (bit-or (array-ref msl stage-id) fn-mask))
    (set! m.stats.stage-calls (+ m.stats.stage-calls 1))))