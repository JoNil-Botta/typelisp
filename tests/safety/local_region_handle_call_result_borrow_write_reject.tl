;; #10288: a local bound from a call returning `(in r (&mut r T))` owns the
;; reference, so a write through it conflicts with a live borrow of its
;; referent.
(import stdlib.arena)

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (in r (&mut r i64))
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (exercise [owner : (& (arena.Arena r))]) : i64
  (let
    [c (mk-cell owner 1)]
    [v (& (deref c))]
    (set! (deref c) 2)
    (deref v)))

(define (main) : i64
  0)