(import stdlib.crypto_bcrypt_pbkdf as kdf)
(import stdlib.format)

(define (show [key : kdf.BcryptPbkdfKey]) : String
  (format.format "{}" key))