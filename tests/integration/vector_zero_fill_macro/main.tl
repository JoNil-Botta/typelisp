(import fill_body)
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define (read-after [n : i64] [divisor : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (fill_body.fill-and-divide
      (while (< i n)
        (iv.push! v 0)
        (set! i (+ i 1)))
      divisor)))

(define (main) : i64
  (read-after 4 0))