;; The constructor of a struct with an opaque field is not a function value outside.
(import adversarial_surface_model as om)

(define (main) : i64
  (let
    [f om.Secret]
    (f 1 2).pub))