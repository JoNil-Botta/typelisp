;; A template's `(-> T T)` parameter rejects a two-argument function.
(define (apply [comptime T : type] [f : (-> T T)] [x : T]) : T
  (f x))

(define (add [x : i64] [y : i64]) : i64
  (+ x y))

(define (main) : i64
  (apply (type i64) add 8))