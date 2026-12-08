;; #7063 adversarial stdlib: vector view with a forged len past capacity traps.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.new)]
    (ivec.push! v 5)
    (set! v.len 100)
    (length (ivec.view (& v)))))