(import stdlib.crypto_ed25519 as ed)
(import stdlib.clone)

(define (duplicate [signer : ed.Ed25519Signer]) : ed.Ed25519Signer
  (clone.deep signer))

(define (main) : i64
  0)