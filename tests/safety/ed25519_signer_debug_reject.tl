(import stdlib.crypto_ed25519 as ed)
(import stdlib.format)

(define (leak [signer : ed.Ed25519Signer]) : unit
  (format.format "{:?}" signer)
  unit)

(define (main) : i64
  0)