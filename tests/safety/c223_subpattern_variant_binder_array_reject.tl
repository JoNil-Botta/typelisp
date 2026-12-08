;; #10953: bare nullary variant name in array sub-pattern is rejected (E0213).
(defenum C
  (A)
  (B))

(define (f [a : (Array C 2)]) : i64
  (match a
    [(array A _) 1]))

(define (main) : i64
  (f (array B A)))