(import stdlib.clone)
(import stdlib.crypto_p256_ecdh as ecdh)

(define (duplicate [pair : ecdh.KeyPair]) : ecdh.KeyPair
  (clone.deep pair))