(import stdlib.crypto_curve25519_field as fe)

(define (admit [slot : fe.Tight] [input : (Ptr (Array u8 32))]) : u64
  (unsafe
    (fe.canonical-mask (fe.decode-rfc7748! slot input))))