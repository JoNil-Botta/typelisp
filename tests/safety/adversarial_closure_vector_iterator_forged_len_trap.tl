;; An iterator with a forged length is still bounds-checked.
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define (main) : i64
  (let
    [v : iv.Vec (iv.new)]
    (iv.push-ref! (&mut v) 42)
    (let
      [it (iv.iterator (& v))]
      (set! it.len 100000)
      (set! it.index 50000)
      (match (iv.next (&mut it))
        [(iv.IterNext.Item x) (deref x)]
        [(iv.IterNext.Done) 0]))))