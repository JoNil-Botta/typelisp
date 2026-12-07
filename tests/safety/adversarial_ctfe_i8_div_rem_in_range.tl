;; Adversarial CTFE differential (#7063, #7863): i8 division and remainder without overflow.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : i8 (ann -128 : i8)]
    [b : i8 (ann 3 : i8)]
    (comptime.expr-int (+ (* 100 (cast (/ a b) : i64)) (cast (% a b) : i64)))))

(define ga : i8
  (ann -128 : i8))
(define gb : i8
  (ann 3 : i8))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (+ (* 100 (cast (/ ga gb) : i64)) (cast (% ga gb) : i64))]
    (if (and (= c r) (= c -4202))
      42
      1)))