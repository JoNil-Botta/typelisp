(import stdlib.format)

(define (main) : i64
  (format.format "{:1$}" "x" (cast 4 : i32))
  0)