;; A macro defined in the family may read its own opaque field.
(import adversarial_surface_model as om)

(define (main) : i64
  (let
    [s (om.make 1)]
    (om.peek-key s)))