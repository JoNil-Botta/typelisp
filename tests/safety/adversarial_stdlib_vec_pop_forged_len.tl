;; #7063 adversarial stdlib: vector pop with a forged len past capacity traps.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.new)]
    (set! v.len 100)
    (match (ivec.pop! v)
      [(ivec.Pop.Ok x) x]
      [(ivec.Pop.Empty) 42])))