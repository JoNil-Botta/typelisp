;; Negative shift count in a comptime fold.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(define (main) : i64
  (comptime (shr 8 (- 0 1))))