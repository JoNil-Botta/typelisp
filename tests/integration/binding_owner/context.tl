(defenum First
  (Fail i64))

(defenum Second
  (Fail i64))

(defmacro (failure [x : Expr]) : Expr
  `(Fail ,x))

(define (first) : First
  (failure 20))

(define (second) : Second
  (failure 22))

(define (main) : i64
  (+
    (match (first)
      [(Fail x) x])
    (match (second)
      [(Fail x) x])))