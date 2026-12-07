;; The private __tl_struct-get form cannot read an opaque field.
(import adversarial_surface_model as om)

(define (main) : i64
  (let
    [s (om.make 1)]
    (__tl_struct-get s key)))