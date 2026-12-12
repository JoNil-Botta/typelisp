(defmacro (emit [_value : i64]) : Decls
  `(define answer : i64
    42))

(emit (/ 1 0))

(define (main) : i64
  0)