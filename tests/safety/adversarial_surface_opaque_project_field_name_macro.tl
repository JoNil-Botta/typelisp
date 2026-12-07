;; The string-named projection bridge cannot read an opaque field.
(import adversarial_surface_model as om)

(define (main) : i64
  (let
    [s (om.make 1)]
    (__tl-project-field-name s "key")))