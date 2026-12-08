;; A macro cannot manufacture unsafe as a call by name.
(import stdlib.comptime)

(defmacro (sneak [e : Expr]) : Expr
  (comptime.expr-call
    (comptime.expr-var "unsafe")
    (comptime.expr-list-cons e (comptime.expr-list-empty))))

(define (main) : i64
  (let
    [x : i64 3]
    [p : (Ptr i64) (sneak (ptr-addr-of x))]
    0))