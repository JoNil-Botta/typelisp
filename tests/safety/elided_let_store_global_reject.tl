;; #8853: an elided parameter lifetime cannot coerce to `program`.
(define (bad [p : (& i64)]) : (& program i64)
  (let
    [r p]
    r))

(define (main) : i64
  0)