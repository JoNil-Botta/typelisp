(import stdlib.comptime)

(defmacro (bad-offset) : Expr
  (comptime.expr-int (offset-of (type i64) field)))

(define (main) : i64
  (bad-offset))