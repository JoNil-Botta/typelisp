;: Only the vector module may construct its mutable iterator: a hand-made
;: cursor could hand out a slot twice.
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
        [iter : (vec.IterMut values)
          (vec.IterMut (vec.slots-mut (&mut values)) 1 0)]
        (consume (vec.next-mut (&mut iter)))))))