(import stdlib.crypto_p256_secret as curve)
(import stdlib.crypto_secret as secret)

(define (main) : i64
  (let
    [raw (secret.fixed-zero (secret.Secret32))]
    (curve.close-scalar-result (curve.private-scalar raw))
    (secret.fixed-length (& raw))))