;; A two-argument function does not fit the one-argument function payload.
(defenum Op
  (Un (-> i64 i64))
  (Bin (-> i64 i64 i64)))

(define (add [x : i64] [y : i64]) : i64
  (+ x y))

(define (main) : i64
  (match (Un add)
    [(Un f) (f 3)]
    [(Bin f) (f 4 6)]))