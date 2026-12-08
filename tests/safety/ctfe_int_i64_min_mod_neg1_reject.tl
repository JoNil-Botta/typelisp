;; i64 minimum % -1 in a comptime fold.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(define (main) : i64
  (comptime (% (ann -9223372036854775808 : i64) -1)))