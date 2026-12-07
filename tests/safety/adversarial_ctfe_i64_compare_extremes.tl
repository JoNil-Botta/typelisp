;; Adversarial CTFE differential (#7063, #7863): comparisons between i64 min and max.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : i64 (ann -9223372036854775808 : i64)]
    [b : i64 (ann 9223372036854775807 : i64)]
    (comptime.expr-int
      (+
        (if (< a b)
          1
          0)
        (if (<= b a)
          2
          0)
        (if (> b a)
          4
          0)
        (if (!= a b)
          8
          0)))))

(define ga : i64
  (ann -9223372036854775808 : i64))
(define gb : i64
  (ann 9223372036854775807 : i64))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64
      (+
        (if (< ga gb)
          1
          0)
        (if (<= gb ga)
          2
          0)
        (if (> gb ga)
          4
          0)
        (if (!= ga gb)
          8
          0))]
    (if (and (= c r) (= c 13))
      42
      1)))