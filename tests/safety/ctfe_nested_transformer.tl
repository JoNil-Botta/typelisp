(import stdlib.comptime)

(defmacro (message) : Expr
  (comptime.expr-string "nested failure"))

(defmacro (m) : Expr
  (comptime.comptime-error (message)))

(define (main) : i64
  (m))