(import stdlib.format)

(define (main) : i64
  (format.format "{name}" (format.named name 7) (format.named name 8))
  0)