(import stdlib.crypto_p256_secret as curve)
(import stdlib.crypto_secret as secret)

(define (extract [value : curve.PrivateScalar]) : secret.SecretNominal
  value.scalar)

(define (main) : i64
  0)