;; A template over T accepts a `(-> T T)` function value.
(define (apply [comptime T : type] [f : (-> T T)] [x : T]) : T
  (f x))

(define (inc [x : i64]) : i64
  (+ x 1))

(define (main) : i64
  (apply (type i64) inc 8))