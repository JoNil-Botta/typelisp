;; #10488: matched through `&mut`, moving the binding after the last use of a
;; mutable borrow of its field is accepted: the loan is dead.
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

(define (exercise [_owner : (& (arena.Arena r))] [om : (&mut r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [w (&mut p.n)]
        (set! (deref w) 1)
        (let
          [q p]
          (set! q.n 5)
          q.n))]
    [(Slot.None) 0]))

(define (main) : i64
  0)