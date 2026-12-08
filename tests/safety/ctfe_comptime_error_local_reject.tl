;; #7946: a `comptime-error` raised while a local macro expands is reported at
;; the `comptime-error` call, with the invocation as the expansion frame.
(import stdlib.comptime)

(defmacro (only-f64 [value : comptime.Expr]) : comptime.Expr
  (comptime.comptime-error "only-f64: rejected"))

(define (main) : i64
  (begin
    (only-f64 1)
    0))