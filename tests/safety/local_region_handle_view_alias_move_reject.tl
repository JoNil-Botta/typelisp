;; #10288: an alias of a payload bound through a shared reference is still a
;; view of borrowed storage: the reference cannot be moved out of it.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (in r (&mut r i64)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise [_owner : (& (arena.Arena r))] [o : (& r (Outer r))]) : i64
  (match o.slot
    [(Slot.Some p)
      (let
        [q p]
        [alias : (&mut r i64) q]
        (deref alias))]
    [(Slot.None) 0]))

(define (main) : i64
  0)