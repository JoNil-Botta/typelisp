;; The cleanup gets a loan even when it runs at scope exit (#11558).
(import stdlib.arena)

(define saved : arena.Arena
  (arena.make))

(define (stash [a : arena.Arena]) : unit
  (set! saved a))

(define (id [a : arena.Arena]) : arena.Arena
  a)

(define (main) : i64
  (let
    [owner (arena.make)]
    (with ([a (id owner) stash]) 1)))