(import stdlib.format)

(define (main) : i64
  (format.format "{}" 7 (format.named name 8))
  0)