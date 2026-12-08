;; Adversarial CTFE differential (#7063, #7863): a self-recursive macro expands 200 levels.
(import stdlib.comptime)

(defmacro (count-down [n : Expr]) : Expr
  (match n
    [(comptime.Expr.Int k)
      (if (= k 0)
        (comptime.expr-int 0)
        `(+ 1 (count-down ,(comptime.expr-int (- k 1)))))]
    [_ (comptime.expr-int -1)]))

(define gn : i64
  200)

(define (main) : i64
  (let
    [c : i64 (count-down 200)]
    (if (= c gn)
      42
      1)))