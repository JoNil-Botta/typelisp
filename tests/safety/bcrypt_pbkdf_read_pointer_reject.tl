(import stdlib.crypto_bcrypt_pbkdf as kdf)
(import stdlib.crypto_secret as secret)

(define (peek [key : (& kdf.BcryptPbkdfKey)]) : secret.SecretReadResult
  (kdf.key-read-pointer key 0 1))