(import stdlib.crypto_x25519 as x)
(import stdlib.crypto_secret as s)

(define (forge [n : s.SecretNominal]) : x.Ephemeral
  (x.Ephemeral n (make-array u8 32)))

(define (main) : i64
  0)