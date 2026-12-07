;; A tuple element cannot hold an opaque type by value.
(import adversarial_surface_model as om)

(define (f [t : (Tuple i64 om.Sealed)]) : i64
  0)

(define (main) : i64
  0)