(import stdlib.format)

(define (render [value : bytes]) : String
  (format.format "{:?}" value))