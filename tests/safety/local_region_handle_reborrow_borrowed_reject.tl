;; #10288: a mutable reborrow through an owning local conflicts with a live
;; shared borrow of its referent.
(import stdlib.arena)

(define (exercise [_owner : (& (arena.Arena r))] [x : (in r (&mut r i64))]) : i64
  (let
    [y x]
    [v (& (deref y))]
    [m (&mut (deref y))]
    (set! (deref m) 1)
    (deref v)))

(define (main) : i64
  0)