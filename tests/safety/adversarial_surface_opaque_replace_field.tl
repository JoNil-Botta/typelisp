;; replace! cannot swap out an opaque field.
(import adversarial_surface_model as om)

(define (main) : i64
  (let
    [s (om.make 1)]
    (replace! s.key 7)))