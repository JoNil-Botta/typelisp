;; #10488: matched through `&mut`, moving the binding while a shared borrow of
;; its field is live moves a borrowed place (Rust E0505): the moved view could
;; write that field.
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
        [k (& p.n)]
        [q p]
        (set! q.n 5)
        (deref k))]
    [(Slot.None) 0]))

(define (main) : i64
  0)