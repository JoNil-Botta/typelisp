;; #10331: matched through a mutable reference, the same shape stays accepted.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defenum Slot
  (:lifetimes r)
  (Some (Box (Holder r)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise [_owner : (& (arena.Arena r))] [om : (&mut r (Outer r))]) : unit
  (match om.slot
    [(Slot.Some p)
      (let
        [y p]
        (set! (deref (deref y).ptr) 9))]
    [(Slot.None) unit]))

(define (main) : i64
  0)