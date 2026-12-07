;; A with-cleanup hook outside the family cannot touch an opaque field.
(import adversarial_surface_model as om)

(define (done [s : (&mut om.Secret)]) : unit
  (set! s.key 0))

(define (main) : i64
  (with ([s (om.make 1) done]) s.pub))