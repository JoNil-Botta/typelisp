;; #10488: matched through `&mut`, moving the binding while a mutable borrow of
;; its field is live would give two live mutable paths to that field; the move
;; is rejected (Rust E0505).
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
        [q p]
        (set! q.n 5)
        (set! (deref w) 1)
        0)]
    [(Slot.None) 0]))

(define (main) : i64
  0)