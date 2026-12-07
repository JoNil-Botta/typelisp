;; A function value that grows a `&mut` vector argument is called inside with-arena.
(import stdlib.iterator)
(import stdlib.arena)
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define (fill [r : (&mut iv.Vec)]) : unit
  (for [i (iterator.range 0 100)]
    (iv.push-ref! r i)))

(define (main) : i64
  (let
    [v : iv.Vec (iv.new)]
    [f : (-> (&mut iv.Vec) unit) fill]
    (with-arena p (f (&mut v)))
    (+ 42 (iv.get (& v) 0 -1))))