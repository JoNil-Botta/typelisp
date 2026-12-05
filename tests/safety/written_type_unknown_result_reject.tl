;; An unknown result type is reported at the written type (#8739).
(define (f [x : i64]) : Nope
  x)

(define (main) : i64
  0)