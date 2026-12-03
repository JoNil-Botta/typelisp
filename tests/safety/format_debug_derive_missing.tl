(import stdlib.format)

(defstruct Point
  (n i64))

(define (main) : i64
  (format.format "{:?}" (Point 1))
  0)