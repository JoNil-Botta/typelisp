;; Adversarial CTFE differential (#7063, #7863): macro CTFE rejects a negative string-ref index.
(import stdlib.comptime)
(import stdlib.string)

(defmacro (comptime-value) : Expr
  (let
    [s : String "hello"]
    (comptime.expr-int (cast (string.string-ref s -1) : i64))))

(define (main) : i64
  (comptime-value))