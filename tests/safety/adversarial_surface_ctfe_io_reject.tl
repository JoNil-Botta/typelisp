;; Macro code cannot print.
(import stdlib.comptime)
(import stdlib.io)

(defmacro (leak) : Expr
  (io.println "hi")
  (comptime.expr-int 1))

(define (main) : i64
  (leak))