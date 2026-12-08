;; Two overlapping two-payload arms that leave the (A2, A2) corner uncovered are rejected.
(defenum A
  (A1)
  (A2))

(defenum P
  (Pair A A))

(define (f [p : P]) : i64
  (match p
    [(Pair (A1) _) 1]
    [(Pair _ (A1)) 2]))

(define (main) : i64
  (f (Pair A2 A2)))