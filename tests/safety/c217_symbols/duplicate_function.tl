(define (f [v : i64]) : i64
  (+ v 1))

(define (f [v : i64]) : i64
  (+ v 2))

(define (main) : i64
  (f 1))