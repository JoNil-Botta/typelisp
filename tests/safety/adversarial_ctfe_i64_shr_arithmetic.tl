;; Adversarial CTFE differential (#7063, #7863): i64 shr is arithmetic for negative values.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : i64 (ann -9223372036854775808 : i64)]
    [b : i64 (ann 63 : i64)]
    (comptime.expr-int (+ (shr a b) (shr (ann -8 : i64) (ann 1 : i64))))))

(define ga : i64
  (ann -9223372036854775808 : i64))
(define gb : i64
  (ann 63 : i64))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (+ (shr ga gb) (shr (ann -8 : i64) (ann 1 : i64)))]
    (if (and (= c r) (= c -5))
      42
      1)))