(import stdlib.clone)
(import stdlib.crypto_p256_secret as curve)

(define (duplicate [value : curve.PrivateScalar]) : curve.PrivateScalar
  (clone.deep value))

(define (main) : i64
  0)