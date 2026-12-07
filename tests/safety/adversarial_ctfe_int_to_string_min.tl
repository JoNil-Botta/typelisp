;; Adversarial CTFE differential (#7063, #7863): int->string of i64 min.
;; The macro builds the string at compile time; main builds it at run time.
(import stdlib.comptime)
(import stdlib.string)

(defmacro (comptime-value) : Expr
  (let
    [v : i64 -9223372036854775808]
    (comptime.expr-string (comptime.int->string v))))

(define gv : i64
  -9223372036854775808)

(define (main) : i64
  (let
    [c : String (comptime-value)]
    [r : String (string.int->string gv)]
    (if (and (string.eq c r) (string.eq c "-9223372036854775808"))
      42
      1)))