;; #10920: shift count equal to the i64 width in a macro body.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(import stdlib.comptime)

(defmacro (ms) : Expr
  (let
    [n : i64 64]
    (comptime.expr-int (shl 1 n))))

(define (main) : i64
  (ms))