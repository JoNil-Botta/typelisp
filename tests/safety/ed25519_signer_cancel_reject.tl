;; A match on `signer-from-seed` cannot let a successful signer fall out of
;; scope without its cleanup (#7385).
(import stdlib.crypto_ed25519 as ed)
(import stdlib.crypto_secret as s)

(define (main) : i64
  (match (ed.signer-from-seed (s.fixed-zero (s.Secret32)))
    [(Ed25519SignerErr _) 1]
    [(Ed25519SignerOk signer) 42]))