;; A template's `(-> T T)` parameter rejects a function over another integer type.
(define (apply [comptime T : type] [f : (-> T T)] [x : T]) : T
  (f x))

(define (inc [x : i32]) : i32
  (+ x 1))

(define (main) : i64
  (apply (type i64) inc 8))