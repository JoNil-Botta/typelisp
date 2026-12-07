;; A closure holding a vector view blocks a push before it is called.
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define (mkv) : iv.Vec
  (let
    [v : iv.Vec (iv.new)]
    (iv.push-ref! (&mut v) 42)
    v))

(define (main) : i64
  (let
    [v : iv.Vec (mkv)]
    [s (iv.view (& v))]
    [f : (-> i64)
      (lambda () : i64
        (array-ref s 0))]
    (iv.push-ref! (&mut v) 1)
    (f)))