;; The prelude set-field bridge cannot write an opaque field.
(import adversarial_surface_model as om)

(define (main) : i64
  (let
    [s (om.make 1)]
    (__tl-project-set-field s key 5)
    s.pub))