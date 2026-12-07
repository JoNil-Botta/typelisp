;; Adversarial CTFE differential (#7063, #7863): macro CTFE rejects an out-of-range string-slice.
;; Runtime substring traps for the same range.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [s : String "hello"]
    (comptime.expr-string (comptime.string-slice s 4 2))))

(define (main) : i64
  (string-length (comptime-value)))