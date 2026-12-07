;; A nested or-pattern plus the remaining inner variant covers the payload.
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
    [(P (Z)) 20]
    [Q 2]))

(define (main) : i64
  (+ (f (P Y)) (f (P Z))))