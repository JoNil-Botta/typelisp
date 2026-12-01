;; #10309: a `&mut` payload bound by a match through a shared reference is
;; reached through that reference wherever it moves, so a binding joining it
;; with a payload matched through `&mut` is written through the shared
;; reference.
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
  [om2 : (&mut r (Outer r))]) : i64
  (match om.slot
    [(Slot.Some p)
      (match om2.slot
        [(Slot.Some p2)
          (let
            [y
              (if c
                p2
                p)]
            (set! (deref y) 9)
            0)]
        [(Slot.None) 0])]
    [(Slot.None) 0]))

(define (main) : i64
  0)