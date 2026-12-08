;; #7063 adversarial stdlib: vector set! with a forged len past capacity traps.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.new)]
    (ivec.push! v 5)
    (set! v.len 100)
    (ivec.set! v 60 9)
    42))