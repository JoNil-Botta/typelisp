;; A wildcard arm cannot drop the signer on an early return (#7385).
(import stdlib.crypto_ed25519 as ed)
(import stdlib.crypto_secret as s)

(define (main) : i64
  (match (ed.signer-from-seed (s.fixed-zero (s.Secret32)))
    [(Ed25519SignerErr _) 1]
    [(Ed25519SignerOk _) (return 42)]))