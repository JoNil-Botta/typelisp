;; #11186: CTFE `expr-shared-call1` binder is structural and cannot be captured
;; by user source naming `__tl_shared_call_value`.
(import stdlib.comptime)

(defmacro (probe-shared-call [v : comptime.Expr]) : comptime.Expr
  (comptime.expr-shared-call1
    `(lambda ([_x : (& i64)]) : i64
      __tl_shared_call_value)
    v))

(define (make-n) : i64
  7)

(define (main) : i64
  (probe-shared-call (make-n)))