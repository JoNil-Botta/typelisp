(defenum First
  (Fail i64)
  (Empty))

(defenum Second
  (Empty)
  (Fail i64))

(defmacro (blank) : Expr
  `Empty)

(defmacro (nothing) : Expr
  `(Empty))

(defmacro (failure [x : Expr]) : Expr
  `(Fail ,x))

(define (read [v : Second]) : i64
  (match v
    [(Fail x) x]
    [Empty 42]))