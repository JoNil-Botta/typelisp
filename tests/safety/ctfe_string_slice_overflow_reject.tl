;; A string-slice whose start + length overflows i64 is out of bounds (#10943).
(import stdlib.comptime)

(defmacro (cv) : Expr
  (comptime.expr-string (comptime.string-slice "hello" 1 9223372036854775807)))

(define (main) : i64
  (string-length (cv)))