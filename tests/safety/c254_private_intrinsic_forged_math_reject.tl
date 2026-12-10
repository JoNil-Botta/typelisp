;; #11186: forged `(module stdlib.math)` header does not grant intrinsic admission.
(module stdlib.math)

(define (main) : i64
  (cast (__tl_float_sqrt 4.0) : i64))