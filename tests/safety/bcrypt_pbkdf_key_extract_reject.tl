(import stdlib.crypto_bcrypt_pbkdf as kdf)
(import stdlib.crypto_secret as secret)

(define (extract [key : kdf.BcryptPbkdfKey]) : secret.SecretBytes
  (unsafe
    key.value))