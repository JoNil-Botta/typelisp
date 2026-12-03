;; #10446: matched through `&mut`, mutable borrows of two different fields of
;; the binding live together borrow disjoint places.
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
        [a (&mut p.n)]
        [b (&mut p.m)]
        (set! (deref a) 1)
        (set! (deref b) 2)
        0)]
    [(Slot.None) 0]))

(define (main) : i64
  0)