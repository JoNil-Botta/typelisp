(import stdlib.crypto_curve25519_field as fe)

(define (long [dst : fe.Tight] [input : (Ptr (Array u8 33))]) : fe.Tight
  (unsafe
    (fe.decode-rfc7748! dst input)))