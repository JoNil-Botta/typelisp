;; Adversarial CTFE differential (#7063, #7863): i64 min / 1 and min % -2 stay in range.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : i64 (ann -9223372036854775808 : i64)]
    [b : i64 (ann 1 : i64)]
    (comptime.expr-int (+ (/ a b) (% a (ann -2 : i64))))))

(define ga : i64
  (ann -9223372036854775808 : i64))
(define gb : i64
  (ann 1 : i64))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (+ (/ ga gb) (% ga (ann -2 : i64)))]
    (if (and (= c r) (= c -9223372036854775808))
      42
      1)))