;; Whole-value assignment and public field writes stay allowed outside.
(import adversarial_surface_model as om)

(define (main) : i64
  (let
    [s (om.make 1)]
    (set! s (om.make 2))
    (set! s.pub 5)
    (om.key-of (& s))))