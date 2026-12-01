;; #10288: a payload bound by value from an owned enum owns its
;; `(in r (&mut r T))` reference, so an annotated local takes it by move.
;; Checked only: no checked program can build such an enum yet (E0211).
(import stdlib.arena)

(defenum Slot
  (:lifetimes r)
  (Some (in r (&mut r i64)))
  (None))

(define (exercise [owner : (arena.Arena r) (:invalidate r)] [slot : (Slot r)]) : i64
  (let
    [read : i64
      (match slot
        [(Slot.Some p)
          (let
            [alias : (&mut r i64) p]
            (deref alias))]
        [(Slot.None) 0])]
    (arena.destroy-safe! owner)
    read))

(define (main) : i64
  0)