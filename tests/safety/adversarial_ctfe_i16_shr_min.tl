;; Adversarial CTFE differential (#7063, #7863): i16 min shr 15 is -1.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : i16 (ann -32768 : i16)]
    [b : i16 (ann 15 : i16)]
    (comptime.expr-int (cast (shr a b) : i64))))

(define ga : i16
  (ann -32768 : i16))
(define gb : i16
  (ann 15 : i16))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (cast (shr ga gb) : i64)]
    (if (and (= c r) (= c -1))
      42
      1)))