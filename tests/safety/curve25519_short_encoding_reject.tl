(import stdlib.crypto_curve25519_field as fe)

(define (short [dst : fe.Tight] [input : (Ptr (Array u8 31))]) : fe.CanonicalAdmission
  (unsafe
    (fe.decode-canonical! dst input)))