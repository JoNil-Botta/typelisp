;; A (in r T) result must not come from a nested with-arena.
(import stdlib.arena)
(import stdlib.string)

(define (mk [x : (& (arena.Arena r))]) : (in r String)
  (with-arena inner (string.int->string 12345)))

(define (main) : i64
  0)