;; A vector view ends at its last use, so a later push is accepted.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.new)]
    (ivec.push-ref! (&mut v) 1)
    (let
      [view (ivec.view (& v))]
      [first : i64 (array-ref view 0)]
      (ivec.push-ref! (&mut v) 2)
      (+ first (ivec.len (& v))))))