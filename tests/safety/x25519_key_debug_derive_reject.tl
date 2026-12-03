;; Following the structural Debug advice outside the owner still cannot print the opaque key.
(import stdlib.crypto_x25519 as x)
(import stdlib.debug)
(import stdlib.format)
(import (stdlib.debug.derive (type stdlib.crypto_x25519.Ephemeral)) as registered)

(define (leak [key : x.Ephemeral]) : unit
  (format.format "{:?}" key)
  unit)

(define (main) : i64
  0)