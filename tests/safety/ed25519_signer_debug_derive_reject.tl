;; Deriving Debug cannot reflect the signer's opaque fields (#7385).
(import stdlib.crypto_ed25519 as ed)
(import stdlib.format)
(import stdlib.debug)
(import (stdlib.debug.derive stdlib.crypto_ed25519.Ed25519Signer) as type-debug)

(define (leak [signer : ed.Ed25519Signer]) : unit
  (format.format "{:?}" signer)
  unit)

(define (main) : i64
  0)