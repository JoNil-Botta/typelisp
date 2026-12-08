;; Adversarial CTFE differential (#7063, #7863): a comptime fold rejects u8 remainder by zero.
(define (main) : i64
  (comptime (cast (% (ann 7 : u8) (ann 0 : u8)) : i64)))