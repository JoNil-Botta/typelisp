;; Nested macro expansion keeps the call-site safety context.
(import adversarial_surface_model as hm)

(defmacro (outer [e : Expr]) : Expr
  `(hm.trusted ,e))

(define (main) : i64
  (let
    [x : i64 3]
    [p (outer (ptr-addr-of x))]
    0))