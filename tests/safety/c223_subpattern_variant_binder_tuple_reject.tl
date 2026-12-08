;; #10953: bare nullary variant name in tuple sub-pattern is rejected (E0213).
(defenum C
  (A)
  (B))

(define (f [t : (Tuple C i64)]) : i64
  (match t
    [(tuple A n) n]))

(define (main) : i64
  (f (tuple B 1)))