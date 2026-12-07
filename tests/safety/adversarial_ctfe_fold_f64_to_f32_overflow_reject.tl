;; Adversarial CTFE differential (#7063, #7863): a comptime f64 -> f32 cast rejects overflow.
(define (main) : i64
  (cast (comptime (cast (ann 1e300 : f64) : f32)) : i64))