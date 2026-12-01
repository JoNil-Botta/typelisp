;; #10288: a local bound from an `if` one of whose branches yields a view is
;; not known to own its reference, and stays a view.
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
  [o : (& r (Outer r))]
  [x : (in r (&mut r i64))]
  [first? : bool]) : i64
  (match o.slot
    [(Slot.Some p)
      (let
        [y
          (if first?
            x
            p)]
        [alias : (&mut r i64) y]
        (deref alias))]
    [(Slot.None) 0]))

(define (main) : i64
  0)