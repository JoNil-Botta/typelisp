(import stdlib.crypto_bcrypt_pbkdf as kdf)
(import stdlib.crypto_secret as secret)

(define (forge [value : secret.SecretBytes]) : kdf.BcryptPbkdfKey
  (unsafe
    (kdf.BcryptPbkdfKey value)))