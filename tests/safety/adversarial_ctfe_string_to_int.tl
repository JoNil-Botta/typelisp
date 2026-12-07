;; Adversarial CTFE differential (#7063, #7863): string >int parses boundary and malformed text alike.
(import stdlib.comptime)
(import stdlib.string)

(defmacro (comptime-value) : Expr
  (let
    [a : String "-9223372036854775808"]
    [b : String "-0"]
    (comptime.expr-int (+ (string.>int a) (string.>int b)))))

(define ga : String
  "-9223372036854775808")
(define gb : String
  "-0")

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (+ (string.>int ga) (string.>int gb))]
    (if (and (= c r) (= c -9223372036854775808))
      42
      1)))