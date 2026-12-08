;; u64 division by zero.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(define (main) : i64
  (comptime (cast (/ (ann 18446744073709551615 : u64) (ann 0 : u64)) : i64)))