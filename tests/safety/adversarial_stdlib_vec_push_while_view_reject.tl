;; #7063 adversarial stdlib: vector push while a Slice view is live is rejected.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.new)]
    (ivec.push! v 1)
    (let
      [s (ivec.view (& v))]
      (ivec.push! v 2)
      (array-ref s 0))))