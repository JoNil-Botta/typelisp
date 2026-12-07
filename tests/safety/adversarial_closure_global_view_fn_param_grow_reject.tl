;; A function-value argument that grows a global vector is called while its view is live.
(import stdlib.iterator)
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define gv : iv.Vec
  (iv.new))

(define (grow) : unit
  (for [i (iterator.range 0 1000)]
    (iv.push-ref! (&mut gv) i)))

(define (first [v : (& src iv.Vec)] [f : (-> unit)]) : i64
  (let
    [s : (& src (Slice i64)) (iv.view v)]
    (f)
    (array-ref s 0)))

(define (main) : i64
  (iv.push-ref! (&mut gv) 42)
  (first (& gv) grow))