(defmacro (ratio [d : Expr]) : Expr
  `(/ 42 ,d))

(defmacro (nested [d : Expr]) : Expr
  `(+ 1 (ratio ,d)))

(defmacro (identity [value : Expr]) : Expr
  value)