;; A `_` payload sub-pattern after a specific one catches the remaining inner variants.
(defenum In
  (X)
  (Y)
  (Z))

(defenum Out
  (P In i64)
  (Q))

(define (f [o : Out]) : i64
  (match o
    [(P (X) n) n]
    [(P _ n) (+ n 1)]
    [Q 0]))

(define (main) : i64
  (+ (f (P X 2)) (f (P Z 3))))