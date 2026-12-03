(import stdlib.byte_buf as buf)
(import stdlib.crypto_p256_ecdh as ecdh)
(import stdlib.crypto_p256_secret as curve)

(define (forge [scalar : curve.PrivateScalar]) : ecdh.KeyPair
  (unsafe
    (ecdh.KeyPair scalar (buf.new))))