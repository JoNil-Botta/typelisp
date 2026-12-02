(import stdlib.format)

(define (main) : i64
  (format.format "{:?}" (box (tuple 1 true)))
  42)