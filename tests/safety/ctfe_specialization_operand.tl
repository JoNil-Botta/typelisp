(define (add [comptime n : i64]) : i64
  (+ n 1))

(define (main) : i64
  (add (/ 1 0)))