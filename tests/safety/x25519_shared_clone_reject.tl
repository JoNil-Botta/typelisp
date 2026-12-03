(import stdlib.crypto_x25519 as x)
(import stdlib.clone)

(define (duplicate [shared : x.SharedSecret]) : x.SharedSecret
  (clone.deep shared))

(define (main) : i64
  0)