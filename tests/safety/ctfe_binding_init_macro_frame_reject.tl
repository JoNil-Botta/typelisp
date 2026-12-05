(defmacro (inner) : Expr
  `(+ 1 true))

(defmacro (outer) : Expr
  `(inner))

(define (main) : i64
  (if (any? [item (outer)]
    (= item 1))
    0
    1))