;; Adversarial CTFE differential (#7063, #7863): a comptime fold rejects f64 division by zero.
;; Runtime produces an infinity; CTFE never materializes non-finite values.
(define (main) : i64
  (cast (comptime (/ (ann 1.0 : f64) (ann 0.0 : f64))) : i64))