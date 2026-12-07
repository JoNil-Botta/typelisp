;; A borrowed opaque enum cannot be matched from outside.
(import adversarial_surface_model as om)

(define (f [t : (& om.Tok)]) : i64
  (match t
    [(om.Tok.TA x) x]
    [_ 0]))

(define (main) : i64
  0)