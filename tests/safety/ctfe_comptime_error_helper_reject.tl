;; #7946: a `comptime-error` reached through a helper the transformer calls is
;; located at the helper call in the transformer body, not at 1:1.
(import stdlib.comptime)

(define (reject-operand) : comptime.Expr
  (comptime.comptime-error "via-helper: rejected"))

(defmacro (via-helper [value : comptime.Expr]) : comptime.Expr
  (reject-operand))

(define (main) : i64
  (begin
    (via-helper 1)
    0))