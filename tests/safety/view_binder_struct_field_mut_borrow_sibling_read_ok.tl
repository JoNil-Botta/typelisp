;; #10446: matched through `&mut`, reading a field of the binding while a
;; mutable borrow of a struct-typed sibling field is live reads a disjoint
;; place.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defstruct Sub
  (a i64)
  (b i64))

(defstruct Pay
  (:lifetimes r)
  (n i64)
  (sub Sub)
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
        [w (&mut p.sub)]
        [k p.n]
        (set! w.a 1)
        k)]
    [(Slot.None) 0]))

(define (main) : i64
  0)