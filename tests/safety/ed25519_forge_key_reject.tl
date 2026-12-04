(import stdlib.crypto_ed25519 as ed)

(define (forge [octets : (Array u8 32)]) : ed.Ed25519PublicKey
  (ed.Ed25519PublicKey octets))