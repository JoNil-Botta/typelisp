;; Adversarial CTFE differential (#7063, #7863): i8 -1 sign-extends into u64.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : i8 (ann -1 : i8)]
    [b : i8 (ann 0 : i8)]
    (comptime.expr-int (cast (+ (cast a : u64) (cast b : u64)) : i64))))

(define ga : i8
  (ann -1 : i8))
(define gb : i8
  (ann 0 : i8))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (cast (+ (cast ga : u64) (cast gb : u64)) : i64)]
    (if (and (= c r) (= c -1))
      42
      1)))