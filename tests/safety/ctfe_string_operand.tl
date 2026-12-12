(import stdlib.comptime)

(defmacro (bad-length) : Expr
  (comptime.expr-int (string-length (comptime.string-slice "hello" 4 2))))

(define (main) : i64
  (bad-length))