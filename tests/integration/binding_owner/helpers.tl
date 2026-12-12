(import math_ops as m)

(define bias : i64
  41)

(define (lane [x : i64]) : i64
  (+ x 41))

(define (nested [x : i64]) : i64
  (lane x))

(define (read-bias [x : i64]) : i64
  (+ x bias))

(define (via-alias [x : i64]) : i64
  (m.shift x))

;; This callee remains out of line when its caller is spliced.
(define (large [x : i64]) : i64
  (+ x (- (+ (- (+ (- (+ x 41) x) 1) 1) 3) 3)))

(define (retained [x : i64]) : i64
  (large x))

;; Keep the nested call in the private helper, beyond the inline limit.
(define (private-lane [x : i64]) : i64
  (+ (+ (+ (+ (+ (+ (+ (lane x) 1) 2) 3) 4) 5) 6) -21))

(defmacro (at [x : Expr]) : Expr
  `(lane ,x))