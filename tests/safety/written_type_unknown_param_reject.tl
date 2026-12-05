;; An unknown parameter type is reported at the written type (#8739).
(define (f [x : Nope]) : i64
  0)

(define (main) : i64
  0)