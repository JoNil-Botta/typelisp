;; Adversarial CTFE differential (#7063, #7863): u8 comparisons use unsigned order.
;; The macro body evaluates the expression at compile time; main recomputes it
;; from globals at run time. Both must equal the runtime-semantics value.
(import stdlib.comptime)

(defmacro (comptime-value) : Expr
  (let
    [a : u8 (ann 0 : u8)]
    [b : u8 (ann 255 : u8)]
    (comptime.expr-int
      (+
        (if (< a b)
          1
          0)
        (if (> b (ann 200 : u8))
          2
          0)))))

(define ga : u8
  (ann 0 : u8))
(define gb : u8
  (ann 255 : u8))

(define (main) : i64
  (let
    [c : i64 (comptime-value)]
    [r : i64
      (+
        (if (< ga gb)
          1
          0)
        (if (> gb (ann 200 : u8))
          2
          0))]
    (if (and (= c r) (= c 3))
      42
      1)))