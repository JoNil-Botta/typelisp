;; #10288: the same under an owner local's region, where the handle's region
;; is the arena the body itself owns.
(import stdlib.arena)

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (in r (&mut r i64))
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (main) : i64
  (let
    [o (arena.make)]
    [c (mk-cell (& o) 42)]
    [v (& (deref c))]
    (set! (deref c) 1)
    (deref v)))