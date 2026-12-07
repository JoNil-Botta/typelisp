;; ptr-read cannot copy an opaque value out, even inside unsafe.
(import adversarial_surface_model as om)

(define (main) : i64
  (let
    [xs : (Array (Ptr om.Sealed) 1) (make-array (Ptr om.Sealed) 1)]
    (unsafe
      (ptr-read (array-ref xs 0)).v)))