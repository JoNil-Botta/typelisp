;; #10288: a local annotated `(in r (&mut r T))` and initialized from the
;; parameter owns the reference, as a plain `(&mut r T)` local does, so a write
;; through it conflicts with a live borrow of its referent.
(import stdlib.arena)

(define (exercise [_owner : (& (arena.Arena r))] [x : (in r (&mut r i64))]) : i64
  (let
    [y : (in r (&mut r i64)) x]
    [v (& (deref y))]
    (set! (deref y) 1)
    (deref v)))

(define (main) : i64
  0)