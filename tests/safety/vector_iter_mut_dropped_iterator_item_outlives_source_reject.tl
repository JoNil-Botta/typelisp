;: Moving the generated mutable Vec iterator away does not free its items
;: from the vector: an item still cannot outlive the vector.
(import stdlib.vector)
(import (vector.vector i64) as vec)

(define (consume [value : (vec.IterMutNext source)]) : unit
  (match value
    [(vec.IterMutNext.Done) unit]
    [(vec.IterMutNext.Item _) unit]))

(define (drop-iter [iter : (vec.IterMut source)]) : unit
  unit)

(define (main) : unit
  (let
    [first : (vec.IterMutNext outer)
      (let
        [values : vec.Vec (vec.new)]
        (begin
          (vec.push! values 7)
          (let
            [iter : (vec.IterMut values) (vec.iterator-mut (&mut values))]
            [item : (vec.IterMutNext values) (vec.next-mut (&mut iter))]
            (begin
              (drop-iter iter)
              item))))]
    (consume first)))