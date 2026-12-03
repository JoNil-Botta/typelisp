(import stdlib.crypto_bcrypt_pbkdf as kdf)

(define (twice [key : kdf.BcryptPbkdfKey]) : i64
  (kdf.close-key key)
  (kdf.key-length (& key)))