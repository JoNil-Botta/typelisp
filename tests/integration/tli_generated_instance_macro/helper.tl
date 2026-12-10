;; A second file importing the same prebuilt generated instance.
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define (start) : iv.Vec
  (let
    [values : iv.Vec (iv.new)]
    (iv.push! values 40)
    values))