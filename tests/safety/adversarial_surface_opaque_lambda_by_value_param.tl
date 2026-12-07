;; A lambda parameter cannot hold an opaque enum by value.
(import adversarial_surface_model as om)

(define (main) : i64
  (let
    [f
      (lambda ([t : om.Tok]) : i64
        0)]
    0))