(import stdlib.crypto_aes256_ctr as ctr)
(import stdlib.crypto_secret as secret)

(define (peek [ciphertext : (& ciphertext bytes)]) : i64
  (match (ctr.decrypt
    (secret.fixed-zero (secret.Secret32))
    (secret.fixed-zero (secret.Secret16))
    ciphertext
    16
    ctr.never-cancelled)
    [(ctr.CtrPlaintextOk plaintext)
      (with
        ([owner plaintext secret.close-bytes])
        (let
          [_storage : secret.SecretStorage (ptr-read owner.handle.storage)]
          0))]
    [(ctr.CtrErr _) 1]))