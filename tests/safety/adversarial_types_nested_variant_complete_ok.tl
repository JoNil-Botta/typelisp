;; Nested variant payload patterns that list every inner variant are exhaustive.
(defenum In
  (X)
  (Y))

(defenum Out
  (P In)
  (Q))

(define (f [o : Out]) : i64
  (match o
    [(P (X)) 1]
    [(P (Y)) 10]
    [Q 100]))

(define (main) : i64
  (+ (f (P X)) (+ (f (P Y)) (- (f Q) 99))))