;; A function global rejects a function of another arity.
(define (add [a : i64] [b : i64]) : i64
  (+ a b))

(define g : (-> i64 i64)
  add)

(define (main) : i64
  (g 1))