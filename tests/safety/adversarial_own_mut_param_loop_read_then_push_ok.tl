;; Reading a view then pushing on each iteration is accepted.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (f [v : (&mut ivec.Vec)]) : i64
  (let
    [acc : i64 0]
    [i : i64 0]
    (while (< i 3)
      (let
        [x : i64 (array-ref (ivec.view v) 0)]
        (set! acc (+ acc x))
        (ivec.push-ref! v x))
      (set! i (+ i 1)))
    acc))

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.new)]
    (ivec.push-ref! (&mut v) 7)
    (f (&mut v))))