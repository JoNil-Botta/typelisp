;; A user macro building comptime.expr-struct-get cannot read an opaque field.
(import adversarial_surface_model as om)
(import stdlib.comptime)

(defmacro (grab [e : Expr]) : Expr
  (comptime.expr-struct-get e "key"))

(define (main) : i64
  (let
    [s (om.make 1)]
    (grab s)))