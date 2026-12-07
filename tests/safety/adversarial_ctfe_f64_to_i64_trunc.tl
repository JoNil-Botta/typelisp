;; Adversarial CTFE differential (#7063, #7863): f64 -> integer casts truncate toward zero.
;; Macro CTFE and runtime casts of in-range f64 values must agree.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [x : f64 (ann -2.5 : f64)]
    [y : f64 (ann -2147483647.9 : f64)]
    (comptime.expr-int (+ (cast x : i64) (cast (cast y : i32) : i64)))))

(define gx : f64
  (ann -2.5 : f64))
(define gy : f64
  (ann -2147483647.9 : f64))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64 (+ (cast gx : i64) (cast (cast gy : i32) : i64))]
    (if (and (= c r) (= c -2147483649))
      42
      1)))