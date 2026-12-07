;; make-array cannot zero-construct a struct with an opaque field outside.
(import adversarial_surface_model as om)

(define (main) : i64
  (let
    [xs : (Array om.Secret 2) (make-array om.Secret 2)]
    (array-ref xs 0).pub))