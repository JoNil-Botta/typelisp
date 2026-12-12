(import stdlib.comptime)

(defmacro (bad-name) : Expr
  (comptime.expr-let-scope
    (comptime.string-slice "name" 2 4)
    (comptime.expr-int 3)
    (comptime.expr-int 1)))

(define (main) : i64
  (bad-name))