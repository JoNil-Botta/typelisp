(import stdlib.format)

(defstruct MissingDisplay
  (value i64))

(define (main) : i64
  (format.format "{}" (MissingDisplay 1))
  0)