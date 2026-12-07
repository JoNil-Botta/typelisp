;; A macro template unsafe does not authorize a spliced operand.
(import adversarial_surface_model as hm)

(define (main) : i64
  (let
    [x : i64 7]
    [p (hm.trusted (ptr-addr-of x))]
    0))