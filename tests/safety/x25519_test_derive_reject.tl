(import stdlib.crypto_x25519 as x)
(import stdlib.crypto_secret as s)

(unsafe
  (define (derive
    [key : (& s.SecretNominal)]
    [peer : (& bytes)]
    [out : (MutPtr (Array u8 32))]) : s.SecretStatus
    (unsafe
      (x.test-derive! key peer out))))

(define (main) : i64
  0)