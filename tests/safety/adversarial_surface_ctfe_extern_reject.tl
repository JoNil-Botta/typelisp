;; Macro code cannot call an extern.
(import stdlib.comptime)

(extern (getpid) : i32)

(defmacro (pid) : Expr
  (comptime.expr-int (cast (getpid) : i64)))

(define (main) : i64
  (pid))