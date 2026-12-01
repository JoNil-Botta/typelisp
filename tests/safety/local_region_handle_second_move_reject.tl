;; #10288: an owning local holds the one exclusive reference: moved once.
(import stdlib.arena)

(define (exercise [_owner : (& (arena.Arena r))] [x : (in r (&mut r i64))]) : i64
  (let
    [y x]
    [a : (&mut r i64) y]
    [b : (&mut r i64) y]
    (+ (deref a) (deref b))))

(define (main) : i64
  0)