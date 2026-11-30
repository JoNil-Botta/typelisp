;; #9536: the parameter is passed on to an ordinary `&mut` helper before its
;; region ends.
(import stdlib.arena)

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (in r (&mut r i64))
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (read-ref [p : (&mut q i64)]) : i64
  (deref p))

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r i64))]) : i64
  (let
    [read : i64 (read-ref x)]
    (arena.destroy-safe! owner)
    read))

(define (main) : i64
  (let
    [o (arena.make)]
    [cell (mk-cell (& o) 42)]
    (exercise o cell)))