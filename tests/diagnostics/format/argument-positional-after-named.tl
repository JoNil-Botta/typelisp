(import stdlib.format)

(define (main) : i64
  (format.format "{} {name}" (format.named name 7) 8)
  0)