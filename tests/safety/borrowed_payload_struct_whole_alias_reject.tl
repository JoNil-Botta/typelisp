;; #10331: matched through a shared reference, an alias of a struct payload
;; keeps its `&mut` field reached through the shared reference.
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
    [(Slot.Some p)
      (let
        [h p]
        (set! (deref h.ptr) 9))]
    [(Slot.None) unit]))

(define (main) : i64
  0)