;: Rewinding a generated mutable Vec iterator from outside the vector module
;: would hand out a live slot again, so its cursor is private.
(import stdlib.vector)
(import (vector.vector i64) as vec)

(define (consume [value : (vec.IterMutNext source)]) : unit
  (match value
    [(vec.IterMutNext.Done) unit]
    [(vec.IterMutNext.Item _) unit]))

(define (main) : unit
  (let
    [values : vec.Vec (vec.new)]
    (begin
      (vec.push! values 7)
      (let
        [iter : (vec.IterMut values) (vec.iterator-mut (&mut values))]
        [first : (vec.IterMutNext values) (vec.next-mut (&mut iter))]
        (begin
          (set! iter.index 0)
          (consume (vec.next-mut (&mut iter)))
          (consume first))))))