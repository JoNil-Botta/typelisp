(import stdlib.clone)
(import stdlib.crypto_bcrypt_pbkdf as kdf)

(define (duplicate [key : kdf.BcryptPbkdfKey]) : kdf.BcryptPbkdfKey
  (clone.deep key))