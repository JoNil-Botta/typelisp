;; size-of cannot inspect an opaque type from outside.
(import adversarial_surface_model as om)
(import stdlib.comptime)

(defmacro (sz [T : type]) : Expr
  (comptime.expr-int (size-of T)))

(define (main) : i64
  (sz om.Sealed))