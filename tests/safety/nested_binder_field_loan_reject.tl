;; Borrowing a field of a move-only nested payload keeps the variant borrowed.
(import stdlib.arena)

(defstruct Sub
  (n i64)
  (other (Box i64)))

(defstruct Pay
  (:lifetimes r)
  (sub Sub)
  (link (&mut r i64)))

(defenum Slot
  (:lifetimes r)
  (Some (Pay r))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (ex [a : (& (arena.Arena r))] [om : (&mut r (Outer r))]) : i64
  (let
    [other (in-arena a (box (cast 7 : i64)))]
    [hold
      (match om.slot
        [(Slot.Some (Pay sub _)) (&mut sub.n)]
        [_ (&mut (deref other))])]
    (let
      [q (&mut om.slot)]
      (set! (deref q) (Slot.None)))
    (deref hold)))

(define (main) : i64
  0)