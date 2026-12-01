;; #10331: matched through a shared reference, a `Box` payload moved into an
;; alias keeps its `&mut` reached through the shared reference.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (Box (&mut r i64)))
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