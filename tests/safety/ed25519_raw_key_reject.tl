(import stdlib.crypto_ed25519 as ed)

(define (misuse
  [key : (& key bytes)]
  [message : (& message bytes)]
  [signature : (& signature bytes)]) : ed.Ed25519VerifyResult
  (ed.verify key message signature))