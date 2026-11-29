;; Two unrelated upper bounds have no common named lifetime (#9087).
(define (pick [x : (& t i64)] [y : (& t i64)]) : (& t i64)
  x)

(define (probe [x : (& a i64)] [y : (& b i64)]) : (& a i64)
  (pick x y))

(define (main) : i64
  0)