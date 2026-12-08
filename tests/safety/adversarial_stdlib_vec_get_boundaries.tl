;; #7063 adversarial stdlib: vector get returns the fallback at -1, len, i64-min and i64-max.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.new)]
    (ivec.push! v 5)
    (+
      (ivec.get (& v) -1 10)
      (ivec.get (& v) 1 10)
      (ivec.get (& v) -9223372036854775808 10)
      (ivec.get (& v) 9223372036854775807 7)
      (ivec.get (& v) 0 0))))