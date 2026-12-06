;; Helper module for ctfe_macro_body_fuel_file_reject (#10789).
(defmacro (spin) : Expr
  (begin
    (while true
      unit)
    (expr-int 0)))