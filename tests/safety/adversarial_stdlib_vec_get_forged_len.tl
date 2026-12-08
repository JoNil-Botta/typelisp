;; #7063 adversarial stdlib: vector get with a forged len past capacity traps instead of reading spare memory.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.new)]
    (ivec.push! v 5)
    (set! v.len 100)
    (ivec.get (& v) 50 42)))