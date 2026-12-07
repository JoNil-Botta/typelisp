;; Adversarial CTFE differential (#7063, #7863): narrowing casts truncate to the target width.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : i64 (ann 300 : i64)]
    [b : i64 (ann 200 : i64)]
    (comptime.expr-int
      (+ (cast (cast a : i8) : i64) (cast (cast b : i8) : i64)))))

(define ga : i64
  (ann 300 : i64))
(define gb : i64
  (ann 200 : i64))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (+ (cast (cast ga : i8) : i64) (cast (cast gb : i8) : i64))]
    (if (and (= c r) (= c -12))
      42
      1)))