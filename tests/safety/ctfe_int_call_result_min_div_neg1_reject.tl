;; A builtin call result builds the i64 minimum, then / -1.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(import stdlib.comptime)

(defmacro (mc) : Expr
  (comptime.expr-int
    (/
      (shl
        (comptime.expr-list-length
          (comptime.expr-list-cons
            (comptime.expr-int 1)
            (comptime.expr-list-empty)))
        63)
      -1)))

(define (main) : i64
  (mc))