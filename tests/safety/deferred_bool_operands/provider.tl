(import stdlib.comptime)

;; A fixed bool precedes a variadic tail with zero, one and two condition uses.
(defmacro (choose [first : bool] [args : bool ...]) : Expr
  (let
    [once (comptime.expr-list-nth args 1)]
    [twice (comptime.expr-list-nth args 2)]
    `(if ,first
      (if ,once
        1
        2)
      (if ,twice
        (if ,twice
          3
          4)
        5))))