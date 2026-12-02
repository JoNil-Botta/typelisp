;; #10331: matched through a shared reference, a write through a `&mut (&mut
;; ..)` payload writes through the shared reference.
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
    [(Slot.Some p) (set! (deref (deref p)) 9)]
    [(Slot.None) unit]))

(define (main) : i64
  0)