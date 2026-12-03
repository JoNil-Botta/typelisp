;; #10446: matched through `&mut`, reading a field of the binding while a
;; mutable borrow of the whole binding is live, then writing through that borrow,
;; reads a mutably borrowed place.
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
        [w (&mut p)]
        [k p.n]
        (set! w.n 1)
        k)]
    [(Slot.None) 0]))

(define (main) : i64
  0)