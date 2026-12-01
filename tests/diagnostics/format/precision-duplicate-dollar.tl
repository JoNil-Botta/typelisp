(import stdlib.format)

(define (main) : i64
  (format.format "{:.1$2$}" 7 2 3)
  0)