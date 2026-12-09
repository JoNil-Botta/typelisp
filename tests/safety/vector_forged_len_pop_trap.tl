;; A pop after a forged huge `len` reads through a checked index and traps
;; (#10945).
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.with-capacity 4)]
    (ivec.push! v 7)
    (set! v.len 9223372036854775807)
    (match (ivec.pop! v)
      [(ivec.Pop.Ok value) value]
      [(ivec.Pop.Empty) 0])))