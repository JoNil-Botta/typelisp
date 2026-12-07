;; A generated option over a Box-recursive enum keeps the list intact.
(import stdlib.option)

(defenum L
  (Nil)
  (Cons i64 (Box L)))

(import (option.option L) as ol)

(define (sum [l : (& L)]) : i64
  (match l
    [Nil 0]
    [(Cons h t) (+ h (sum t))]))

(define (main) : i64
  (match (ol.some (Cons 1 (box (Cons 2 (box (Cons 3 (box Nil)))))))
    [(Some l) (sum (& l))]
    [None 0]))