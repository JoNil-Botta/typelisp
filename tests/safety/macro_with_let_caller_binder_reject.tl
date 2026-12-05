;; The caller names the `with` binder, so the binder and the caller's use share
;; the caller's key; moving it into an ordinary `let` is rejected (#10782).
(import stdlib.comptime)

(defstruct Res
  (:cleanup drop-res)
  (n i64))

(defmacro (with-res-named [binding : ExprBindingClause] [body : Expr]) : i64
  (comptime.expr-resource-scope
    (comptime.expr-binding-clause-name binding)
    (comptime.expr-binding-clause-init binding)
    `drop-res
    body
    false))

(define (main) : i64
  (with-res-named
    [owner (Res 1)]
    (let
      [x owner]
      0)))