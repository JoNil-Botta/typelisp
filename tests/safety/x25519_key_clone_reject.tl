(import stdlib.crypto_x25519 as x)
(import stdlib.clone)

(define (duplicate [key : x.Ephemeral]) : x.Ephemeral
  (clone.deep key))

(define (main) : i64
  0)