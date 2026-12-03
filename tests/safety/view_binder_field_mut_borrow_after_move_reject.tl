;; #10488: matched through `&mut`, binding the binding to another local moves
;; it, as for a `&mut` parameter: a later borrow of its field uses a moved
;; value.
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
        [q p]
        [w (&mut p.n)]
        (set! q.n 5)
        (set! (deref w) 1)
        0)]
    [(Slot.None) 0]))

(define (main) : i64
  0)