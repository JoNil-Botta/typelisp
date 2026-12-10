;; #11186: forged `(module stdlib.eq)` macro does not inherit stdlib authority.
(module stdlib.eq)

(import stdlib.comptime)

(defmacro (forged-eq [a : comptime.Expr] [b : comptime.Expr]) : comptime.Expr
  `(__tl_string_eq ,a ,b))

(define (main) : i64
  (if (forged-eq "a" "a")
    1
    0))