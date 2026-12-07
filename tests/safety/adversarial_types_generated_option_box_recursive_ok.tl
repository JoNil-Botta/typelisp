;; A generated option over a Box-recursive enum keeps the tree intact.
(import stdlib.option)

(defenum T
  (Leaf)
  (Node i64 (Box T) (Box T)))

(import (option.option T) as ot)

(define (sum [t : (& T)]) : i64
  (match t
    [Leaf 0]
    [(Node v l r) (+ v (+ (sum l) (sum r)))]))

(define (main) : i64
  (match (ot.some
    (Node
      1
      (box (Node 2 (box Leaf) (box Leaf)))
      (box (Node 3 (box Leaf) (box Leaf)))))
    [(Some t) (sum (& t))]
    [None 0]))