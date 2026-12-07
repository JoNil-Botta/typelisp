;; Adversarial CTFE differential (#7063, #7863): bit-and, bit-or and bit-xor over the sign bit.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : i64 (ann -9223372036854775808 : i64)]
    [b : i64 (ann -1 : i64)]
    (comptime.expr-int (+ (bit-and a b) (bit-xor (bit-or a (ann 5 : i64)) b)))))

(define ga : i64
  (ann -9223372036854775808 : i64))
(define gb : i64
  (ann -1 : i64))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (+ (bit-and ga gb) (bit-xor (bit-or ga (ann 5 : i64)) gb))]
    (if (and (= c r) (= c -6))
      42
      1)))