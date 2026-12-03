(import stdlib.crypto_p256_ecdh as ecdh)
(import stdlib.crypto_p256_secret as curve)

(define (extract [pair : ecdh.KeyPair]) : curve.PrivateScalar
  (unsafe
    pair.scalar))