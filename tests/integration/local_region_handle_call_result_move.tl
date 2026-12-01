;; #10288: a local bound from a call returning `(in r (&mut r T))` owns the
;; reference: it is written through and then moved into an annotated local.
(import stdlib.arena)

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (in r (&mut r i64))
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (exercise [owner : (& (arena.Arena r))]) : i64
  (let
    [c (mk-cell owner 41)]
    (set! (deref c) (+ (deref c) 1))
    (let
      [d : (&mut r i64) c]
      (deref d))))

(define (main) : i64
  (let
    [o (arena.make)]
    [read : i64 (exercise (& o))]
    (arena.destroy-safe! o)
    read))