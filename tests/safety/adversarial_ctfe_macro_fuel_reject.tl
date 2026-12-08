;; Adversarial CTFE differential (#7063, #7863): a non-terminating macro loop hits the CTFE fuel limit.
;; Rejected deterministically instead of hanging the compiler.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [i : i64 0]
    (while (>= i 0)
      (set! i (+ i 1)))
    (comptime.expr-int i)))

(define (main) : i64
  (comptime-value))