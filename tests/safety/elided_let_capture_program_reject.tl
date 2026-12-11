;; #8853: a closure capturing an elided parameter reference cannot coerce it to `program`.
(define (bad [p : (& i64)]) : (& program i64)
  (let
    [f
      (lambda ([k : i64]) : (& program i64)
        p)]
    (f 1)))

(define (main) : i64
  0)