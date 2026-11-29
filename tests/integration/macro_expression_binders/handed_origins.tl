(import stdlib.comptime)

(defmacro (two [outer : Expr] [inner : Expr] [body : Expr]) : Expr
  (match outer
    [(comptime.Expr.Var first)
      (match inner
        [(comptime.Expr.Var second)
          (comptime.expr-let-scope
            first
            `(cast 1 : i64)
            (comptime.expr-let-scope second `(cast 2 : i64) body))]
        [_ (comptime.comptime-error "expected inner binder")])]
    [_ (comptime.comptime-error "expected outer binder")]))

(defmacro (bridge [outer : Expr] [body : Expr]) : Expr
  `(two ,outer x ,body))

(defmacro (bridge-renamed [outer : Expr] [body : Expr]) : Expr
  `(two ,outer y ,body))

(defmacro (start) : i64
  `(bridge x x))

(defmacro (start-renamed) : i64
  `(bridge-renamed x x))

(define (main) : i64
  (if (= (start) 1)
    (if (= (start-renamed) 1)
      42
      2)
    1))