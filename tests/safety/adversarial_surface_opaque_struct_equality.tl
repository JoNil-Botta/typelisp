;; Structural equality cannot compare an opaque field from outside.
(import adversarial_surface_model as om)

(define (main) : i64
  (if (= (om.make 1) (om.make 1))
    1
    0))