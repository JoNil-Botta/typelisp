;: A generated mutable Vec iterator is not Copy: binding it moves it, so
;: two copies cannot hand out the same slot.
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
        [copy : (vec.IterMut values) iter]
        (begin
          (consume (vec.next-mut (&mut copy)))
          (consume (vec.next-mut (&mut iter))))))))