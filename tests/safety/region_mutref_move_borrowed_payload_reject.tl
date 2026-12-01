;; #9536: a payload bound through a shared reference is a view of borrowed
;; storage, whatever its type: the reference cannot be moved out of it.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (in r (&mut r i64)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise [owner : (& (arena.Arena r))] [o : (& r (Outer r))]) : i64
  (match o.slot
    [(Slot.Some p)
      (let
        [alias : (&mut r i64) p]
        (deref alias))]
    [(Slot.None) 0]))

(define (main) : i64
  0)