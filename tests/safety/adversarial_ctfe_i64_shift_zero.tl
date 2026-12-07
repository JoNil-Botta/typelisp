;; Adversarial CTFE differential (#7063, #7863): a shift by zero is the identity.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : i64 (ann -9223372036854775808 : i64)]
    [b : i64 (ann 0 : i64)]
    (comptime.expr-int (bit-xor (shl a b) (shr a b)))))

(define ga : i64
  (ann -9223372036854775808 : i64))
(define gb : i64
  (ann 0 : i64))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (bit-xor (shl ga gb) (shr ga gb))]
    (if (and (= c r) (= c 0))
      42
      1)))