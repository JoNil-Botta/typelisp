;; A closed signer cannot sign again.
(import stdlib.crypto_ed25519 as ed)

(define (again [signer : ed.Ed25519Signer] [message : (& bytes)]) : ed.Ed25519SignResult
  (ed.close-signer signer)
  (ed.sign (&mut signer) message))

(define (main) : i64
  0)