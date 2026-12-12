(defmacro (fill-and-divide [loop : Expr] [divisor : Expr]) : Expr
  `(begin
    ,loop
    (/ 83 ,divisor)))