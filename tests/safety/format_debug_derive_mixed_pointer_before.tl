(import stdlib.format)

(define (mixed [value : (&mut p (Ptr i64))]) : String
  (unsafe
    (format.format "{0:?}/{0:p}" value)))

(define (main) : i64
  0)