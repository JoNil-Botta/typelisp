;; Adversarial CTFE differential (#7063, #7863): string-length counts UTF-8 bytes.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [s : String "héllo日"]
    (comptime.expr-int (string-length s))))

(define gs : String
  "héllo日")

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (string-length gs)]
    (if (and (= c r) (= c 9))
      42
      1)))