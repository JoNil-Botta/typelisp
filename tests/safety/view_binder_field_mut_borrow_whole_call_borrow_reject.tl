;; #10446: matched through `&mut`, passing a shared borrow of the whole
;; binding to a call while a mutable borrow of its field is live borrows a
;; mutably borrowed place, as a `let`-bound borrow of it does.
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
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (read-pay [q : (& (Pay r))]) : i64
  q.n)

(define (exercise [_owner : (& (arena.Arena r))] [om : (&mut r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [w (&mut p.n)]
        [k (read-pay (& p))]
        (set! (deref w) 1)
        k)]
    [(Slot.None) 0]))

(define (main) : i64
  0)