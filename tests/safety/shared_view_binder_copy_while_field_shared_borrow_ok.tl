;; #10488: matched through `&`, the binding is a shared view: binding it to
;; another local while a shared borrow of its field is live only reads it.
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

(define (exercise [_owner : (& (arena.Arena r))] [om : (& r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [k (& p.n)]
        [q p]
        (+ q.n (deref k)))]
    [(Slot.None) 0]))

(define (main) : i64
  0)