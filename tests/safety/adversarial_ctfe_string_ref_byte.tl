;; Adversarial CTFE differential (#7063, #7863): string-ref reads one UTF-8 byte.
(import stdlib.comptime)
(import stdlib.string)

(defmacro (comptime-value) : Expr
  (let
    [s : String "héllo"]
    (comptime.expr-int (cast (string.string-ref s 1) : i64))))

(define gs : String
  "héllo")

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (cast (string.string-ref gs 1) : i64)]
    (if (and (= c r) (= c 195))
      42
      1)))