;; #10309: a store through a view of a `&mut` writes the referent behind it,
;; so it conflicts with a live borrow of that referent: a shared borrow,
;; across a reassignment, written through an `if` join.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (in r (&mut r i64)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise
  [_owner : (& (arena.Arena r))]
  [om : (&mut r (Outer r))]
  [c : bool]
  [x : (in r (&mut r i64))]
  [x2 : (in r (&mut r i64))]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [y
          (if c
            x2
            p)]
        (let
          [v (& (deref y))]
          (set! y x)
          (set! (deref y) 1)
          (deref v)))]
    [(Slot.None) 0]))

(define (main) : i64
  0)