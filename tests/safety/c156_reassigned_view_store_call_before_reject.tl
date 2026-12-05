;; #10693: a match binder `p` of `om.slot` reassigned somewhere in its scope still views `om`'s memory where no reassignment reaches: a reborrow of `k` stored through a call taking `(&mut p.inner)` before a later conditional reassignment of `p` lands in `om`'s `r`, so the later write to `(deref k)` conflicts.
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

(define (store [h : (&mut s (Holder r))] [x : (&mut r i64)]) : unit
  (set! h.ptr x))

(define (ex
  [a : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [hv : (&mut r i64)]
  [c : bool]) : i64
  (let
    [k : (&mut r i64) (mk-cell a 1)]
    (match om.slot
      [(Slot.Some p)
        (store (&mut p.inner) (&mut (deref k)))
        (when c (set! p (Pay 1 (Holder hv))))]
      [_ unit])
    (set! (deref k) 2)
    0))

(define (main) : i64
  0)