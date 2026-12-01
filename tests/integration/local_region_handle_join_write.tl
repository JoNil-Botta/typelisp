;; #10288: a local bound from an `if` whose branches both yield an owned
;; `(in r (&mut r T))` reference owns it, and is written through.
(import stdlib.arena)

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (in r (&mut r i64))
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (exercise
  [_owner : (& (arena.Arena r))]
  [x : (in r (&mut r i64))]
  [z : (in r (&mut r i64))]
  [first? : bool]) : i64
  (let
    [y : (in r (&mut r i64))
      (if first?
        x
        z)]
    (set! (deref y) (+ (deref y) 2))
    (deref y)))

(define (main) : i64
  (let
    [o (arena.make)]
    [a (mk-cell (& o) 40)]
    [b (mk-cell (& o) 7)]
    [read : i64 (exercise (& o) a b true)]
    (arena.destroy-safe! o)
    read))