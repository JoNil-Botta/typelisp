;; #10446: matched through `&mut`, writing a field of the binding while a
;; mutable borrow of a sibling field is live writes a disjoint place.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defstruct Pay
  (:lifetimes r)
  (n i64)
  (m i64)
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
        (set! p.m 2)
        (set! (deref w) 1)
        0)]
    [(Slot.None) 0]))

(define (main) : i64
  0)