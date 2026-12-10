;; #11186: CTFE `expr-shared-let-scope` binder is structural and cannot be
;; captured by user source naming `__tl_shared_scope_value`.
(import stdlib.comptime)

(defmacro (probe-shared-scope [v : comptime.Expr]) : comptime.Expr
  (comptime.expr-shared-let-scope
    (comptime.syntax-name-fresh "ref-item")
    v
    `__tl_shared_scope_value))

(define (make-n) : i64
  7)

(define (main) : i64
  (probe-shared-scope (make-n)))