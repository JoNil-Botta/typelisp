;; A function value cannot be cast to an integer outside unsafe.
(define (f [x : i64]) : i64
  x)

(define (main) : i64
  (cast f : i64))