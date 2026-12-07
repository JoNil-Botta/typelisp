;; A by-name pattern naming only public fields is still reserved to the family.
(import adversarial_surface_model as om)

(define (main) : i64
  (match (om.make 3)
    [(fields pub) pub]))