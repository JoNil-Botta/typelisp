;; #10331: matched through a shared reference, a `&mut` bound by a struct
;; pattern inside the payload, then aliased, is still reached through the shared
;; reference.
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (ptr (&mut r i64)))

(defenum Slot
  (:lifetimes r)
  (Some (Holder r))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise [_owner : (& (arena.Arena r))] [om : (& r (Outer r))]) : unit
  (match om.slot
    [(Slot.Some (Holder q))
      (let
        [y q]
        (set! (deref y) 9))]
    [(Slot.None) unit]))

(define (main) : i64
  0)