(import stdlib.comptime)
(import stdlib.io)

;; Repeat an authored checked access so lowering records more than 2,049
;; source spans, even though optimization can remove redundant checks.
(defmacro (many-checks [check : Expr]) : Expr
  (let
    [checks : comptime.ExprList (comptime.expr-list-empty)]
    [i : i64 0]
    (while (< i 2050)
      (set! checks (comptime.expr-list-cons check checks))
      (+= i 1))
    `,(comptime.expr-begin-unit checks)))

(define (main) : i64
  (let
    [index : i64 (io.arg-count)]
    [items : (Array i64 1) (array 42)]
    (many-checks (array-ref items (- index 1)))
    (array-ref items index)))