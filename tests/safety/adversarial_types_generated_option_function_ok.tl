;; A generated option over a function type carries a callable payload.
(import stdlib.option)
(import (option.option (-> i64 i64)) as of)

(define (dbl [x : i64]) : i64
  (* 2 x))

(define (main) : i64
  (match (of.some dbl)
    [(Some g) (g 4)]
    [None 0]))