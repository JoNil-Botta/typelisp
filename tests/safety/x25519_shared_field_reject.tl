(import stdlib.crypto_x25519 as x)
(import stdlib.crypto_secret as s)

(define (leak [shared : x.SharedSecret]) : s.SecretFixed
  shared.value)

(define (main) : i64
  0)