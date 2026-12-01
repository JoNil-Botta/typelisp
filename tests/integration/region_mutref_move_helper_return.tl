;; #9536: a helper returns the moved reference, which is used before the
;; region ends.
(import stdlib.arena)

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (in r (&mut r i64))
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (id-ref [p : (&mut q i64)]) : (&mut q i64)
  p)

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r i64))]) : i64
  (let
    [back (id-ref x)]
    [read : i64 (+ (deref back) 2)]
    (arena.destroy-safe! owner)
    read))

(define (main) : i64
  (let
    [o (arena.make)]
    [cell (mk-cell (& o) 40)]
    (exercise o cell)))