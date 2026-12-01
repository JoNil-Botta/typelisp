;; #10309: a `&mut` payload bound by a match through a shared reference is
;; reached through that reference wherever it moves, so a write through a
;; binding an `if` joins it into is a write through the shared reference.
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
  [x : (in r (&mut r i64))]) : unit
  (match om.slot
    [(Slot.Some p)
      (let
        [y
          (if c
            x
            p)]
        (set! (deref y) 9))]
    [(Slot.None) unit]))

(define (main) : i64
  0)