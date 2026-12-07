;; A vector captured by value is moved into the closure; the original cannot be pushed afterwards.
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define (main) : i64
  (let
    [v : iv.Vec (iv.new)]
    (iv.push-ref! (&mut v) 42)
    (let
      [f : (-> i64)
        (lambda () : i64
          (iv.get (& v) 0 0))]
      (iv.push-ref! (&mut v) 1)
      (f))))