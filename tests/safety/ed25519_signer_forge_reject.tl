(import stdlib.crypto_ed25519 as ed)
(import stdlib.crypto_secret as s)

(define (forge [n : s.SecretNominal]) : ed.Ed25519Signer
  (ed.Ed25519Signer n (make-array u8 32)))

(define (main) : i64
  0)