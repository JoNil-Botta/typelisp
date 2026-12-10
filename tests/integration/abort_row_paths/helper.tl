;; A division expanded into the caller, so its abort row names this file
;; while the caller's own rows name main.tl.
(defmacro (helper-ratio [divisor : Expr]) : Expr
  `(/ 91 ,divisor))