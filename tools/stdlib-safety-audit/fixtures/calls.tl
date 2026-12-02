(define (left [n : i64]) : i64
  (+ n 1))

(define (right [n : i64]) : i64
  (- n 1))

(define (bridge [n : i64]) : i64
  (left n))

(define (outer [n : i64]) : i64
  (bridge n))

(define (local-call [left : (-> i64 i64)] [n : i64]) : i64
  (left n))

(define (cycle-a [n : i64]) : i64
  (if (> n 0)
    (cycle-b (- n 1))
    n))

(define (cycle-b [n : i64]) : i64
  (cycle-a n))

(define (platform [n : i64]) : i64
  (cfg windows (right n) (left n)))

(define (main) : i64
  (outer 0))