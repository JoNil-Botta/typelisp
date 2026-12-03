;; #10446: matched through `&mut`, reading a `bool` field of the binding
;; while a mutable borrow of an `i64` field is live reads a disjoint place.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defstruct Pay
  (:lifetimes r)
  (n i64)
  (f bool)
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
        [k p.f]
        (set! (deref w) 1)
        (if k
          1
          0))]
    [(Slot.None) 0]))

(define (main) : i64
  0)