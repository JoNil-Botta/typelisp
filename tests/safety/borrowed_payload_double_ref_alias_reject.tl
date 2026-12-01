;; #10331: matched through a shared reference, an alias of a `&mut (&mut ..)`
;; payload writes its inner referent through the shared reference.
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
        [y p]
        (set! (deref (deref y)) 9))]
    [(Slot.None) unit]))

(define (main) : i64
  0)