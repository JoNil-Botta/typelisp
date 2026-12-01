;; #10290: a mutable reborrow of the parameter's referent conflicts with a
;; live shared borrow of it, as for a plain `(&mut r T)` parameter.
(import stdlib.arena)

(define (exercise [_owner : (& (arena.Arena r))] [x : (in r (&mut r i64))]) : i64
  (let
    [v (& (deref x))]
    [inner (&mut (deref x))]
    (set! (deref inner) 1)
    (deref v)))

(define (main) : i64
  0)