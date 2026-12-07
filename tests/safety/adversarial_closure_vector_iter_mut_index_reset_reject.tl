;; Resetting a mutable iterator's index while its item is live would alias two `&mut`.
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define (main) : i64
  (let
    [v : iv.Vec (iv.new)]
    (iv.push-ref! (&mut v) 1)
    (let
      [it (iv.iterator-mut (&mut v))]
      (match (iv.next-mut (&mut it))
        [(iv.IterMutNext.Item a)
          (set! it.index 0)
          (match (iv.next-mut (&mut it))
            [(iv.IterMutNext.Item b)
              (set! (deref a) 40)
              (set! (deref b) (+ (deref a) 2))
              (deref a)]
            [(iv.IterMutNext.Done) 0])]
        [(iv.IterMutNext.Done) 0]))))