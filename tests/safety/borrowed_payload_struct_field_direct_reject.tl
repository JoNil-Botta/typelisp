;; #10331: matched through a shared reference, a write through the `&mut` field
;; of a struct payload writes through the shared reference.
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
    [(Slot.Some p) (set! (deref p.ptr) 9)]
    [(Slot.None) unit]))

(define (main) : i64
  0)