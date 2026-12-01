;; #10288: an inferred alias of the parameter owns the reference too.
(import stdlib.arena)

(define (exercise [_owner : (& (arena.Arena r))] [x : (in r (&mut r i64))]) : i64
  (let
    [y x]
    [v (& (deref y))]
    (set! (deref y) 1)
    (deref v)))

(define (main) : i64
  0)