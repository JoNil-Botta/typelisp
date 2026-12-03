(import stdlib.crypto_x25519 as x)
(import stdlib.crypto_secret as s)

(define (leak
  [key : (& s.SecretNominal)]
  [peer : (& bytes)]
  [out : (MutPtr u8)]) : s.SecretStatus
  (unsafe
    (x.derive! (x.Derivation key out) peer)))

(define (main) : i64
  0)