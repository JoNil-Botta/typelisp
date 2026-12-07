;; A closure growing its by-value captured vector is called inside with-arena.
(import stdlib.iterator)
(import stdlib.arena)
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define (main) : i64
  (let
    [v : iv.Vec (iv.new)]
    [f : (-> i64)
      (lambda () : i64
        (for [i (iterator.range 0 100)]
          (iv.push-ref! (&mut v) 42))
        (iv.get (& v) 0 -1))]
    (with-arena p (f))
    (with-arena q (f))
    (f)))