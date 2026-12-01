;; #10309: a `&mut` payload bound by a match through a shared reference is
;; reached through that reference wherever it moves, so a closure capturing an
;; alias of it takes a `&mut` out of the shared reference.
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (in r (&mut r i64)))
  (None))

(defstruct Outer
  (:lifetimes r)
  (slot (Slot r)))

(define (exercise [_owner : (& (arena.Arena r))] [om : (& r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (let
        [q p]
        [f
          (lambda ()
            (deref q))]
        (f))]
    [(Slot.None) 0]))

(define (main) : i64
  0)