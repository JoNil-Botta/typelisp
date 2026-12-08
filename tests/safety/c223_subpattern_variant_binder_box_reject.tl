;; #10953: bare nullary variant name in box sub-pattern is rejected (E0213).
(defenum C
  (A)
  (B))

(defenum W
  (Wrap (Box C)))

(define (f [w : W]) : i64
  (match w
    [(Wrap (box A)) 1]))

(define (main) : i64
  (f (Wrap (box B))))