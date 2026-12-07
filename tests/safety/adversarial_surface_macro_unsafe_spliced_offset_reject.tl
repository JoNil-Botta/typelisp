;; A spliced ptr-offset inside a template unsafe stays safe-checked.
(import adversarial_surface_model as hm)

(define (main) : i64
  (let
    [p : (Ptr i64) (ptr-null : (Ptr i64))]
    (hm.read-raw (ptr-offset p 1))))