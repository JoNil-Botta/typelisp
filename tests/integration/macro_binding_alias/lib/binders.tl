(import stdlib.comptime)
(import stdlib.comptime.ExprBindingClause as Binding)
(import stdlib.comptime.ExprClause as Clause)

(defmacro (apply-one [binding : Binding] [body : Expr ...]) : i64
  (comptime.expr-let-scope
    (comptime.expr-binding-clause-name binding)
    (comptime.expr-binding-clause-init binding)
    (comptime.expr-list-nth body 0)))

(defmacro (let-pair [bindings : Binding ...]) : i64
  (let
    [outer : ExprBindingClause
      (comptime.expr-binding-clause-list-nth bindings 0)]
    [inner : ExprBindingClause
      (comptime.expr-binding-clause-list-nth bindings 1)]
    (comptime.expr-let-scope
      (comptime.expr-binding-clause-name outer)
      (comptime.expr-binding-clause-init outer)
      (comptime.expr-binding-clause-init inner))))

(defmacro (first-of [clause : Clause]) : i64
  (comptime.expr-clause-first clause))