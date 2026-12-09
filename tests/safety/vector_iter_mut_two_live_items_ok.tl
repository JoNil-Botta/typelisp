;: Two items from one generated mutable Vec iterator may be live together:
;: they borrow the vector, not the iterator, as Rust's IterMut items do (#9293).
(import stdlib.vector)
(import (vector.vector i64) as vec)

(define (add-second-to-first [values : (&mut source vec.Vec)]) : unit
  (let
    [iter : (vec.IterMut source) (vec.iterator-mut values)]
    [a : (vec.IterMutNext source) (vec.next-mut (&mut iter))]
    [b : (vec.IterMutNext source) (vec.next-mut (&mut iter))]
    (match a
      [(vec.IterMutNext.Item x)
        (match b
          [(vec.IterMutNext.Item y) (set! (deref x) (+ (deref x) (deref y)))]
          [(vec.IterMutNext.Done) unit])]
      [(vec.IterMutNext.Done) unit])))

(define (main) : i64
  (let
    [values : vec.Vec (vec.new)]
    (begin
      (vec.push! values 20)
      (vec.push! values 22)
      (add-second-to-first (&mut values))
      (vec.get (& values) 0 0))))