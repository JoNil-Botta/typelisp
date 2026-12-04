;; #10693: a match binder `p` of `om.slot` reassigned on some paths still views `om`'s memory on the others: a reborrow of `k` stored into it through a call taking `&mut p.inner` lands in `om`'s `r`, so `k` stays borrowed and the later write to `(deref k)` conflicts.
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
        (when c (set! p (Pay 1 (Holder hv))))
        (store (&mut p.inner) (&mut (deref k)))]
      [_ unit])
    (set! (deref k) 2)
    0))

(define (main) : i64
  0)