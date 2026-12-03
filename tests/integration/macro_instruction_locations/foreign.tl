(import leaf)
(import stdlib.comptime)

(define (pass [value : i64]) : i64
  value)

(defmacro (typed-ratio [divisor : Expr]) : Expr
  (comptime.expr-call
    `pass
    (comptime.expr-list-cons
      (comptime.expr-call
        `leaf.ratio
        (comptime.expr-list-cons divisor (comptime.expr-list-empty)))
      (comptime.expr-list-empty))))