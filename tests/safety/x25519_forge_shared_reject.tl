(import stdlib.crypto_x25519 as x)
(import stdlib.crypto_secret as s)

(define (forge [n : s.SecretFixed]) : x.SharedSecret
  (x.SharedSecret n))

(define (main) : i64
  0)