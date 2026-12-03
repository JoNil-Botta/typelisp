(import stdlib.crypto_x25519 as x)

(define (again [key : x.Ephemeral] [peer : (& bytes)]) : x.Agreement
  (x.close-agreement (x.agree key peer))
  (x.agree key peer))

(define (main) : i64
  0)