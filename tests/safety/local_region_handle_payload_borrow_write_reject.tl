;; #10288: a payload bound by value from an owned enum owns its reference, so
;; a write through it conflicts with a live borrow of its referent.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (in r (&mut r i64)))
  (None))

(define (exercise [_owner : (& (arena.Arena r))] [slot : (Slot r)]) : i64
  (match slot
    [(Slot.Some p)
      (let
        [v (& (deref p))]
        (set! (deref p) 1)
        (deref v))]
    [(Slot.None) 0]))

(define (main) : i64
  0)