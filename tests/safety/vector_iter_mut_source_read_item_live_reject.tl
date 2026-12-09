;: A generated mutable Vec iterator item keeps the vector exclusively
;: borrowed: the vector cannot be read while the item is live.
(import stdlib.vector)
(import (vector.vector i64) as vec)

(define (consume [value : (vec.IterMutNext source)]) : unit
  (match value
    [(vec.IterMutNext.Done) unit]
    [(vec.IterMutNext.Item _) unit]))

(define (main) : i64
  (let
    [values : vec.Vec (vec.new)]
    (begin
      (vec.push! values 7)
      (let
        [iter : (vec.IterMut values) (vec.iterator-mut (&mut values))]
        [first : (vec.IterMutNext values) (vec.next-mut (&mut iter))]
        [count : i64 (vec.len (& values))]
        (begin
          (consume first)
          count)))))