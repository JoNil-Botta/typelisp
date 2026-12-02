;; #10331: matched through a shared reference, a mutable reborrow of the inner
;; referent of a `&mut (&mut ..)` payload is a mutable borrow through the shared
;; reference.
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
        [y (&mut (deref (deref p)))]
        (set! (deref y) 9))]
    [(Slot.None) unit]))

(define (main) : i64
  0)