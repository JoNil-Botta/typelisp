;; A nested or-pattern that omits one inner variant leaves the match non-exhaustive.
(defenum In
  (X)
  (Y)
  (Z))

(defenum Out
  (P In)
  (Q))

(define (f [o : Out]) : i64
  (match o
    [(P (or (X) (Y))) 1]
    [Q 2]))

(define (main) : i64
  (f (P Z)))