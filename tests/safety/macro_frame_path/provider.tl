;; The caller is shorter than either nested invocation's template line.
(defmacro (accumulate [source : Expr] [delta : Expr]) : Expr
  `(let
    [total : i64 0]
    (for [item ,source]
      (+= total ,delta))
    total))

(defmacro (forward [source : Expr] [delta : Expr]) : Expr
  `(accumulate ,source ,delta))