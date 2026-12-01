;; #10288: a local bound from a field of an owned struct owns the field's
;; `(in r (&mut r T))` reference, so an annotated local takes it by move.
;; Checked only: no checked program can build such a struct yet (E0211).
(import stdlib.arena)

(defstruct Holder
  (:lifetimes r)
  (cell (in r (&mut r i64))))

(define (exercise [owner : (arena.Arena r) (:invalidate r)] [h : (Holder r)]) : i64
  (let
    [y h.cell]
    [alias : (&mut r i64) y]
    [read : i64 (deref alias)]
    (arena.destroy-safe! owner)
    read))

(define (main) : i64
  0)