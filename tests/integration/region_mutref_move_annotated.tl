;; #9536: a parameter `(in r (&mut r T))` of an arena brand holds the
;; exclusive reference itself, so an annotated local takes it by move.
(import stdlib.arena)

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (in r (&mut r i64))
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r i64))]) : i64
  (let
    [alias : (&mut r i64) x]
    [read : i64 (deref alias)]
    (arena.destroy-safe! owner)
    read))

(define (main) : i64
  (let
    [o (arena.make)]
    [cell (mk-cell (& o) 42)]
    (exercise o cell)))