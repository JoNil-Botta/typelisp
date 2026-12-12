(import stdlib.comptime)

(defmacro (bad-branches) : Expr
  (comptime.expr-if
    (comptime.expr-bool true)
    (comptime.comptime-error "then operand")
    (comptime.comptime-error "else operand")))

(define (main) : i64
  (bad-branches))