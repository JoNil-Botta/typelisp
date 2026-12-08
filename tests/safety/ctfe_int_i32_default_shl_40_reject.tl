;; Two unannotated literals use the i32 default, so a shift by 40 is out of range.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(define (main) : i64
  (comptime (cast (shl 1 40) : i64)))