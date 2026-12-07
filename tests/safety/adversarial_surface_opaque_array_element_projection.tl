;; Projecting from an array element cannot reach an opaque field.
(import adversarial_surface_model as om)

(define (main) : i64
  (let
    [xs : (Array om.Secret 2) (array (om.make 1) (om.make 2))]
    (array-ref xs 1).key))