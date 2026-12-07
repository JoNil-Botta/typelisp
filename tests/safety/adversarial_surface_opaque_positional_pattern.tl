;; A positional constructor pattern cannot destructure an opaque field.
(import adversarial_surface_model as om)

(define (main) : i64
  (let
    [s (om.make 1)]
    (match s
      [(om.Secret p k) (+ p k)])))