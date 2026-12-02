(import stdlib.crypto_p256_ecdh as ecdh)
(import stdlib.crypto_random as random)

(define (deterministic
  [provider : (-> (&mut out bytes) random.CryptoRandomHostStep)]) : ecdh.KeyGenResult
  (ecdh.generate-from (ecdh.Injected 1 provider)))