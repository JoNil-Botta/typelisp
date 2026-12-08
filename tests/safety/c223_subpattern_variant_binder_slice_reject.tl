;; #10953: bare nullary variant name in slice sub-pattern is rejected (E0213).
(defenum C
  (A)
  (B))

(define (f [a : (& a (Array C 2))]) : i64
  (match a
    [(slice A & _) 1]))

(define (main) : i64
  (let
    [a : (Array C 2) (array B A)]
    (f (& a))))