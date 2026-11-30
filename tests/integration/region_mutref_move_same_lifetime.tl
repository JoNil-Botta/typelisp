;; #9536: the moved handle keeps its lifetime, and writes through the alias
;; reach the arena cell.
(import stdlib.arena)

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (in r (&mut r i64))
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (bump [_owner : (& (arena.Arena r))] [x : (in r (&mut r i64))]) : i64
  (let
    [alias : (&mut r i64) x]
    (set! (deref alias) (+ (deref alias) 1))
    (deref alias)))

(define (main) : i64
  (let
    [o (arena.make)]
    [cell (mk-cell (& o) 41)]
    [seen : i64 (bump (& o) cell)]
    (arena.destroy-safe! o)
    seen))