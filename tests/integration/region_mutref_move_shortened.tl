;; #9536: the moved handle's outer lifetime shortens to a local's (SPEC
;; 3.10.3) under a borrowed owner, whose brand outlives the body.
(import stdlib.arena)

(define (mk-cell [a : (& (arena.Arena r))] [v : i64]) : (in r (&mut r i64))
  (let
    [b (in-arena a (box v))]
    (&mut (deref b))))

(define (shorten [_owner : (& (arena.Arena r))] [x : (in r (&mut r i64))]) : i64
  (let
    [anchor : i64 1]
    [alias : (&mut anchor i64) x]
    (set! (deref alias) (+ (deref alias) anchor))
    (deref alias)))

(define (main) : i64
  (let
    [o (arena.make)]
    [cell (mk-cell (& o) 41)]
    [seen : i64 (shorten (& o) cell)]
    (arena.destroy-safe! o)
    seen))