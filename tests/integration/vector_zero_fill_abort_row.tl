;; The first abort after a rewritten zero-fill loop (ZERO-FILL) still reports
;; its own source line: the rewritten nodes carry no span of their own.
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define bad-index : i64
  4)

(define (read-after [n : i64] [at : i64]) : i64
  (let
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (iv.push! v 0)
      (set! i (+ i 1)))
    (+ i (array-ref (iv.view (& v)) at))))

(define (main) : i64
  (read-after 4 bad-index))