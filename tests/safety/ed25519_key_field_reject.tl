(import stdlib.crypto_ed25519 as ed)

(define (steal [key : ed.Ed25519PublicKey]) : (Array u8 32)
  key.octets)