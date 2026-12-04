(import stdlib.crypto_bcrypt_pbkdf as kdf)

(define (raw [state : (MutPtr u32)]) : unit
  (kdf.bcrypt-hash! state))