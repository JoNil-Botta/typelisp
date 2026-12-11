;; A local type annotation may erase the brand but not the loan.
(import stdlib.arena)

(define saved : arena.Arena
  (arena.make))

(define (stash [a : arena.Arena]) : unit
  (let
    [copy : arena.Arena a]
    (set! saved copy)))

(define (main) : i64
  0)