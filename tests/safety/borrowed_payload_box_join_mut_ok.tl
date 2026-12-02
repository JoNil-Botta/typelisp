;; #10331: matched through a mutable reference, the same shape stays accepted.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (Box (&mut r i64)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise [_owner : (& (arena.Arena r))] [om : (&mut r (Outer r))]) : unit
  (match om.slot
    [(Slot.Some p)
      (let
        [y
          (if (> (deref (deref p)) 0)
            p
            p)]
        (set! (deref (deref y)) 9))]
    [(Slot.None) unit]))

(define (main) : i64
  0)