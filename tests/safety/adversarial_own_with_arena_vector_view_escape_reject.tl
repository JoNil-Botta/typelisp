;; A view of a region vector must not escape with-arena.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [keep : (Array i64 1) (array 0)]
    [n : i64
      (with-arena
        r
        (let
          [v : ivec.Vec (ivec.new)]
          (ivec.push-ref! (&mut v) 7)
          (ivec.view (& v))))]
    n))