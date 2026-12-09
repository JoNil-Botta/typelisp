;: A generated mutable Vec iterator item borrows the vector, so it cannot
;: outlive the vector.
(import stdlib.vector)
(import (vector.vector i64) as vec)

(define (consume [value : (vec.IterMutNext source)]) : unit
  (match value
    [(vec.IterMutNext.Done) unit]
    [(vec.IterMutNext.Item _) unit]))

(define (main) : unit
  (let
    [first : (vec.IterMutNext outer)
      (let
        [values : vec.Vec (vec.new)]
        (begin
          (vec.push! values 7)
          (let
            [iter : (vec.IterMut values) (vec.iterator-mut (&mut values))]
            (vec.next-mut (&mut iter)))))]
    (consume first)))