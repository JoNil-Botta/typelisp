;; A for loop over a borrowed vector blocks pushes to it.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.new)]
    (ivec.push-ref! (&mut v) 1)
    (for [x (& v)]
      (ivec.push-ref! (&mut v) (deref x)))
    (ivec.len (& v))))