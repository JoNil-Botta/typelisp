;; Macro code cannot use raw-pointer operations.
(import stdlib.comptime)

(defmacro (raw) : Expr
  (let
    [x : i64 5]
    (comptime.expr-int
      (unsafe
        (ptr-read (ptr-addr-of x))))))

(define (main) : i64
  (raw))