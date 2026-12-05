;; #10693: a match binder `p` of `om.slot` reassigned somewhere in its scope still views `om`'s memory where no reassignment reaches: the twin of c156_reassigned_view_store_else_reject: `p` is reassigned on both branches of an `if` before a reborrow of `k` is stored into `p.inner.ptr`, so it lands in the binder's own value and the later write to `(deref k)` is accepted.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defstruct Pay
  (:lifetimes r)
  (n i64)
  (inner (Holder r)))

(defenum Slot
  (:lifetimes r)
  (Some (Pay r))
  (Ref (&mut r i64))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (&mut r i64)
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (ex
  [a : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [hv : (&mut r i64)]
  [c : bool]) : i64
  (let
    [k : (&mut r i64) (mk-cell a 1)]
    (match om.slot
      [(Slot.Some p)
        (if c
          (set! p (Pay 1 (Holder hv)))
          (set! p (Pay 2 (Holder hv))))
        (set! p.inner.ptr (&mut (deref k)))]
      [_ unit])
    (set! (deref k) 2)
    0))

(define (main) : i64
  0)