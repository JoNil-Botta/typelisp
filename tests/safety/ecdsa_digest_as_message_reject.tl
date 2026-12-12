(import stdlib.crypto_ecdsa as ecdsa)
(import stdlib.crypto_sha256 as sha)

(define (misuse
  [key : (& ecdsa.PublicKey)]
  [digest : (& digest sha.Sha256Digest)]
  [signature : (& signature bytes)]) : ecdsa.EcdsaVerifyResult
  (ecdsa.verify key (ecdsa.EcdsaSha256) digest signature))