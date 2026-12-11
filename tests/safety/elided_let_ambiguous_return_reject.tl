;; #8853: an elided reference return with two elided inputs stays ambiguous.
(define (bad [a : (& i64)] [b : (& i64)]) : (& i64)
  (let
    [r a]
    r))

(define (main) : i64
  0)