;; A &mut parameter does not allow writing an opaque field.
(import adversarial_surface_model as om)

(define (poke [s : (&mut om.Secret)]) : unit
  (set! s.key 7))

(define (main) : i64
  0)