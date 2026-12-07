;; A struct holding a vector view keeps the vector borrowed across a push.
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define (mkv) : iv.Vec
  (let
    [v : iv.Vec (iv.new)]
    (iv.push-ref! (&mut v) 42)
    v))

(defstruct VH
  (:lifetimes r)
  (s (& r (Slice i64))))

(define (main) : i64
  (let
    [v : iv.Vec (mkv)]
    [h : (VH v) (VH (iv.view (& v)))]
    (iv.push-ref! (&mut v) 1)
    (array-ref h.s 0)))