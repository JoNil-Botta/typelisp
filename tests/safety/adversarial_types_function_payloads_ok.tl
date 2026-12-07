;; Enum payloads of different function types each call with their own arity.
(defenum Op
  (Un (-> i64 i64))
  (Bin (-> i64 i64 i64)))

(define (neg1 [x : i64]) : i64
  (- 0 x))

(define (add [x : i64] [y : i64]) : i64
  (+ x y))

(define (run [o : Op]) : i64
  (match o
    [(Un f) (f 3)]
    [(Bin f) (f 4 6)]))

(define (main) : i64
  (+ (run (Un neg1)) (run (Bin add))))