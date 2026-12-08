;; Adversarial CTFE differential (#7063, #7863): remainder takes the dividend's sign.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : i64 (ann -7 : i64)]
    [b : i64 (ann 2 : i64)]
    (comptime.expr-int (+ (* 10 (% a b)) (% (neg a) (neg b))))))

(define ga : i64
  (ann -7 : i64))
(define gb : i64
  (ann 2 : i64))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (+ (* 10 (% ga gb)) (% (neg ga) (neg gb)))]
    (if (and (= c r) (= c -9))
      42
      1)))