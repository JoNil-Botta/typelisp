;; #10309: an alias of a `&mut` payload bound by a match through a shared
;; reference stays usable for reads, directly and through a join.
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
  [om : (& r (Outer r))]
  [c : bool]
  [x : (in r (&mut r i64))]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [q p]
        [direct : i64 (deref q)]
        [joined
          (if c
            x
            q)]
        (+ direct (deref joined)))]
    [(Slot.None) 0]))

(define (main) : i64
  0)