(import stdlib.crypto_ed25519 as ed)
(import stdlib.crypto_secret as s)

(define (leak [signer : ed.Ed25519Signer]) : s.SecretNominal
  signer.expanded)

(define (main) : i64
  0)