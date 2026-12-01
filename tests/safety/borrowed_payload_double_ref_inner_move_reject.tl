;; #10331: matched through a shared reference, the inner `&mut` of a `&mut (&mut
;; ..)` payload cannot be moved out of the shared reference.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (&mut r (&mut r i64)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise [_owner : (& (arena.Arena r))] [om : (& r (Outer r))]) : unit
  (match om.slot
    [(Slot.Some p)
      (let
        [y (deref p)]
        (set! (deref y) 9))]
    [(Slot.None) unit]))

(define (main) : i64
  0)