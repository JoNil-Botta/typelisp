(import stdlib.crypto_x25519 as x)
(import stdlib.format)

(define (leak [shared : x.SharedSecret]) : unit
  (format.format "{:?}" shared)
  unit)

(define (main) : i64
  0)