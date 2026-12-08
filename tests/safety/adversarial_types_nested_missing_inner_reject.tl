;; A nested variant pattern that omits one inner variant leaves the match non-exhaustive.
(defenum In
  (X)
  (Y))

(defenum Out
  (P In)
  (Q))

(define (f [o : Out]) : i64
  (match o
    [(P (X)) 1]
    [Q 2]))

(define (main) : i64
  (f (P Y)))