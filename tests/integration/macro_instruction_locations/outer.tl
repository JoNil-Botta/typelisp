(import leaf)

(defmacro (mixed [quoted : Expr] [caller : Expr] [outer : Expr]) : Expr
  `(+ (+ (leaf.ratio ,quoted) ,caller) (% 85 ,outer)))

(defmacro (read-place [place : Expr]) : Expr
  `(let
    [address (& ,place)]
    (deref address)))

(import stdlib.comptime)

;; A constructed branch has no invocation span around the nested macro call.
(defmacro (constructed-ratio [divisor : Expr]) : Expr
  (comptime.expr-if
    (comptime.expr-bool true)
    (comptime.expr-call
      `leaf.ratio
      (comptime.expr-list-cons divisor (comptime.expr-list-empty)))
    (comptime.expr-int 0)))

(define (offset [index : i64]) : i64
  (+ index 0))

(defmacro (ratio-slice [data : Expr] [divisor : Expr]) : Expr
  (comptime.expr-call
    `slice-view
    (comptime.expr-list-cons
      data
      (comptime.expr-list-cons
        (comptime.expr-call
          `leaf.ratio
          (comptime.expr-list-cons divisor (comptime.expr-list-empty)))
        (comptime.expr-list-cons
          (comptime.expr-int 1)
          (comptime.expr-list-empty))))))