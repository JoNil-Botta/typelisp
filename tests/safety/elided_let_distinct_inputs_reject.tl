;; #8853: two elided input lifetimes remain distinct (SPEC 3.10.1).
(define (bad [a : (& i64)] [b : (& i64)]) : i64
  (let
    [x a]
    (set! x b)
    (deref x)))

(define (main) : i64
  0)