;; #10309: a `&mut` payload bound by a match through a shared reference is
;; reached through that reference wherever it moves, so returning an alias of
;; it takes a `&mut` out of the shared reference.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (&mut r i64))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise
  [_owner : (& (arena.Arena r))]
  [om : (& r (Outer r))]
  [x : (&mut r i64)]) : (&mut r i64)
  (match om.slot
    [(Slot.Some p)
      (let
        [q p]
        q)]
    [(Slot.None) x]))

(define (main) : i64
  0)