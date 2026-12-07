;; Overlapping two-payload arms plus the missing corner are exhaustive; the corner arm is the one taken.
(defenum A
  (A1)
  (A2))

(defenum P
  (Pair A A))

(define (f [p : P]) : i64
  (match p
    [(Pair (A1) _) 1]
    [(Pair _ (A1)) 2]
    [(Pair (A2) (A2)) 3]))

(define (main) : i64
  (f (Pair A2 A2)))