;; #10288: a local bound from an `(in r (&mut r T))` parameter owns the
;; reference, so an annotated local takes it from the alias by move.
(import stdlib.arena)

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (in r (&mut r i64))
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r i64))]) : i64
  (let
    [a x]
    [b : (&mut r i64) a]
    [read : i64 (deref b)]
    (arena.destroy-safe! owner)
    read))

(define (main) : i64
  (let
    [o (arena.make)]
    [cell (mk-cell (& o) 42)]
    (exercise o cell)))