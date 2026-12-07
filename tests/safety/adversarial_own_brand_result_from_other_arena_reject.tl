;; A (in r T) result must not be allocated in a different arena brand.
(import stdlib.arena)
(import stdlib.string)

(define (mk [x : (& (arena.Arena r))] [y : (& (arena.Arena q))]) : (in r String)
  (in-arena (deref y) (string.int->string 12345)))

(define (main) : i64
  0)