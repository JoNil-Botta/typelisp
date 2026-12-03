(import stdlib.crypto_x25519 as x)

(define (forge [data : (& bytes)]) : x.KeyResult
  (x.test-key data))

(define (main) : i64
  0)