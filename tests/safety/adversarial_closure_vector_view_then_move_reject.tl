;; A vector cannot be moved while its view is live.
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define (mkv) : iv.Vec
  (let
    [v : iv.Vec (iv.new)]
    (iv.push-ref! (&mut v) 42)
    v))

(define (sink [v : iv.Vec]) : i64
  (iv.len (& v)))

(define (main) : i64
  (let
    [v : iv.Vec (mkv)]
    [s (iv.view (& v))]
    (sink v)
    (array-ref s 0)))