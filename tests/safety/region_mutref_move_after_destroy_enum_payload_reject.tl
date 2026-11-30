;; #9536: an enum holding the moved reference ends with the arena.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (&mut r i64))
  (None))

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r i64))]) : i64
  (let
    [slot : (Slot r) (Slot.Some x)]
    (arena.destroy-safe! owner)
    (match slot
      [(Slot.Some p) (deref p)]
      [(Slot.None) 0])))

(define (main) : i64
  0)