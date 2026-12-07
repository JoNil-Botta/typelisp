;; Adversarial CTFE differential (#7063, #7863): string-slice at the end and of a multibyte char.
;; The macro builds the string at compile time; main builds it at run time.
(import stdlib.comptime)
(import stdlib.string)

(defmacro (comptime-value) : Expr
  (let
    [s : String "héllo"]
    (comptime.expr-string
      (comptime.string-append
        (comptime.string-slice s 1 2)
        (comptime.string-slice s 6 0)))))

(define gs : String
  "héllo")

(define (main) : i64
  (let
    [c : String (comptime-value)]
    [r : String
      (string.concat (string.substring gs 1 2) (string.substring gs 6 0))]
    (if (and (string.eq c r) (string.eq c "é"))
      42
      1)))