;; A non-terminating macro loop exhausts fuel.
(import stdlib.comptime)

(defmacro (spin) : Expr
  (let
    [i : i64 0]
    (while true
      (set! i (+ i 1)))
    (comptime.expr-int i)))

(define (main) : i64
  (spin))