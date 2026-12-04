(import stdlib.crypto_x25519 as x)
(import stdlib.format)

(define (leak [key : x.Ephemeral]) : unit
  (format.format "{:?}" key)
  unit)

(define (main) : i64
  0)