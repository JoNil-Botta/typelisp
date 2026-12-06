;; Helper module for ctfe_macro_body_diag_file_reject (#10789).
(defmacro (spin) : Expr
  (let
    [scan : i64 0]
    (while (< scan 1000000)
      (set! scan (+ scan 1)))
    (expr-int scan)))