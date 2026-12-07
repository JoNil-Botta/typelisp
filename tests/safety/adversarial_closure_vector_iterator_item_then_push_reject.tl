;; An iterator item reference blocks a push that may reallocate.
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
    [it (iv.iterator (& v))]
    (match (iv.next (&mut it))
      [(iv.IterNext.Item x)
        (iv.push-ref! (&mut v) 1)
        (deref x)]
      [(iv.IterNext.Done) 0])))