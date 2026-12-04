(import stdlib.crypto_x25519 as x)
(import stdlib.crypto_secret as s)

(define (leak [key : x.Ephemeral]) : s.SecretNominal
  key.scalar)

(define (main) : i64
  0)