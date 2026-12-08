;; Adversarial CTFE differential (#7063, #7863): a comptime fold rejects f64 overflow.
(define (main) : i64
  (cast (comptime (* (ann 1e308 : f64) (ann 10.0 : f64))) : i64))