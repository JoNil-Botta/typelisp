;; Comptime reflection cannot name an opaque field.
(import adversarial_surface_model as om)
(import stdlib.comptime)

(defmacro (fname [T : type]) : Expr
  (comptime.expr-string (struct-field-name T 1)))

(define (main) : i64
  (string-length (fname om.Secret)))