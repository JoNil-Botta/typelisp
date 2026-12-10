;; #11186: user expression macro emitting a compiler-private intrinsic is rejected.
(import stdlib.comptime)

(defmacro (user-eq [a : comptime.Expr] [b : comptime.Expr]) : comptime.Expr
  `(__tl_string_eq ,a ,b))

(define (main) : i64
  (if (user-eq "a" "a")
    1
    0))