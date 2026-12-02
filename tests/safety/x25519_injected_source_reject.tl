(import stdlib.crypto_x25519 as x)

(define (forge [data : (Array u8 32)]) : x.KeyResult
  (x.generate-from (x.Seed data)))

(define (main) : i64
  0)