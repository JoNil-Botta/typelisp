;; Adversarial CTFE differential (#7063, #7863): -0.0 and 0.0 compare equal.
;; Macro CTFE and runtime float comparisons must agree.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [n : f64 (neg (ann 0.0 : f64))]
    [p : f64 (ann 0.0 : f64)]
    (comptime.expr-int
      (+
        (if (= n p)
          1
          0)
        (if (< n p)
          2
          0)
        (if (<= p n)
          4
          0)))))

(define gn : f64
  (neg (ann 0.0 : f64)))
(define gp : f64
  (ann 0.0 : f64))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64
      (+
        (if (= gn gp)
          1
          0)
        (if (< gn gp)
          2
          0)
        (if (<= gp gn)
          4
          0))]
    (if (and (= c r) (= c 5))
      42
      1)))