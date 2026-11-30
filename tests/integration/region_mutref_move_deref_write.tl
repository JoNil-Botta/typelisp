;; #9536: the parameter is the reference itself, so its referent is written in
;; place through `deref`.
(import stdlib.arena)

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (in r (&mut r i64))
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r i64))]) : i64
  (begin
    (set! (deref x) (+ (deref x) 1))
    (let
      [read : i64 (deref x)]
      (arena.destroy-safe! owner)
      read)))

(define (main) : i64
  (let
    [o (arena.make)]
    [cell (mk-cell (& o) 41)]
    (exercise o cell)))