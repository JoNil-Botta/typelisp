;; Comptime division by zero is a diagnostic.
(import stdlib.comptime)

(defmacro (dz) : Expr
  (let
    [n : i64 0]
    (comptime.expr-int (/ 10 n))))

(define (main) : i64
  (dz))