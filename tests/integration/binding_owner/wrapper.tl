(import stdlib.string)

(define (body [x : i64]) : i64
  (+
    x
    (if (eq "a" "a")
      41
      70)))