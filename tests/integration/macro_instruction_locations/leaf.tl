;; The division shares a line and column with the caller's division in main.tl.
;;
;; Both divisions use dynamic divisors. Distinct dividends identify each
;; instruction in assembly even when the source coordinates collide.
;;
;; The nested expansion returns to the surrounding macro before the remainder.
;; Keep the padding when moving the caller's division.
(defmacro (ratio [divisor : Expr]) : Expr
  `(+ (- 10000 9999) (/ 83 ,divisor)))