;; #7063 adversarial stdlib: vector push with a negative forged len traps.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.new)]
    (set! v.len -3)
    (ivec.push! v 9)
    42))