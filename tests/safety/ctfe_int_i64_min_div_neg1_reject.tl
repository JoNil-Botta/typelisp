;; #10920: i64 minimum / -1 in a macro body.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(import stdlib.comptime)

(defmacro (md) : Expr
  (let
    [n : i64 -1]
    [m : i64 -9223372036854775808]
    (comptime.expr-int (/ m n))))

(define (main) : i64
  (md))