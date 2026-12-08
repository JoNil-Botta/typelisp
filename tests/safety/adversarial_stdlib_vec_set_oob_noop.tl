;; #7063 adversarial stdlib: vector set! ignores -1, len and i64-min indices.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.new)]
    (ivec.push! v 42)
    (ivec.set! v 1 9)
    (ivec.set! v -1 9)
    (ivec.set! v -9223372036854775808 9)
    (ivec.get (& v) 0 0)))