;; #10331: matched through a shared reference, reading through the payload stays
;; accepted.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (Box (&mut r i64)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise [_owner : (& (arena.Arena r))] [om : (& r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [a (deref (deref p))]
        [y p]
        (+ a (deref (deref y))))]
    [(Slot.None) 0]))

(define (main) : i64
  0)