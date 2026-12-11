;; #8853: returning a let-bound reference to a local through an elided output still fails.
(define (bad [p : (& i64)]) : (& i64)
  (let
    [local : i64 1]
    [r (& local)]
    r))

(define (main) : i64
  0)