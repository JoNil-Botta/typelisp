;: Scalar-only bodies (written parameters, early returns, loops, calls, a
;: module value's writes) stay admitted and lowered exactly as before.
(define total : i64
  0)

(define (step [n : i64] [limit : i64]) : i64
  (while (< n limit)
    (when (= n 40) (return (+ n 2)))
    (set! n (+ n 1)))
  n)

(define (bump [n : i64]) : i64
  (set! total (+ total n))
  total)

(define (scoped [n : i64]) : i64
  (with-arena phase (+ n 1)))

(define (pick [flag : bool] [a : i64] [b : i64]) : i64
  (if flag
    a
    b))

(define (main) : i64
  (bump (scoped -1))
  (+ (pick (> (step 3 100) 41) (step 0 1000) 7) total))