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