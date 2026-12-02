;; #10331: matched through a shared reference, reading through the payload stays
;; accepted.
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

(define (exercise [_owner : (& (arena.Arena r))] [om : (& r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [a (deref (deref p).ptr)]
        [y p]
        (+ a (deref (deref y).ptr)))]
    [(Slot.None) 0]))

(define (main) : i64
  0)