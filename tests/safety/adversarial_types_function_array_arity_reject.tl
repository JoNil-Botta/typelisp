;; A fixed-array literal rejects function elements of different arities.
(define (a1 [x : i64]) : i64
  (+ x 1))

(define (a2 [x : i64] [y : i64]) : i64
  (+ x y))

(define (main) : i64
  (let
    [fs (array a1 a2)]
    ((array-ref fs 0) 1)))