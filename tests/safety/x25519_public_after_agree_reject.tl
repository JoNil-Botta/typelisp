(import stdlib.crypto_x25519 as x)

(define (stale [key : x.Ephemeral] [peer : (& bytes)]) : (Array u8 32)
  (x.close-agreement (x.agree key peer))
  (x.public-key (& key)))

(define (main) : i64
  0)