;; #10446: matched through `&mut`, reading a field of the binding in a loop
;; while a mutable borrow of that field is live reads a mutably borrowed place.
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
        [k : i64 0]
        (begin
          (while (< k 3)
            (set! k (+ k p.n)))
          (set! (deref w) 1)
          k))]
    [(Slot.None) 0]))

(define (main) : i64
  0)