;; #10446: matched through `&mut`, a field written before a mutable borrow of
;; it, then a sibling field read while that borrow is live: disjoint places.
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
      (begin
        (set! p.n 5)
        (let
          [w (&mut p.n)]
          [k p.m]
          (set! (deref w) 1)
          k))]
    [(Slot.None) 0]))

(define (main) : i64
  0)