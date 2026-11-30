;; #9536: a `&mut` helper reborrows the parameter for the call, as it does a
;; plain `(&mut r T)` parameter, so the parameter is used again afterwards.
(import stdlib.arena)

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (in r (&mut r i64))
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (bump [p : (&mut q i64)]) : unit
  (set! (deref p) (+ (deref p) 1)))

(define (read-ref [p : (&mut q i64)]) : i64
  (deref p))

(define (exercise
  [owner : (arena.Arena r) (:invalidate r)]
  [x : (in r (&mut r i64))]) : i64
  (begin
    (bump x)
    (bump x)
    (let
      [read : i64 (read-ref x)]
      (arena.destroy-safe! owner)
      read)))

(define (main) : i64
  (let
    [o (arena.make)]
    [cell (mk-cell (& o) 40)]
    (exercise o cell)))