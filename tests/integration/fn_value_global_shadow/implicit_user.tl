(import stdlib.string)

(define (compare) : i64
  (if (string-eq "a" "a")
    42
    2))