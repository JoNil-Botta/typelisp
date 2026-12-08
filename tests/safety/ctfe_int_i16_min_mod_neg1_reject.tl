;; i16 minimum % -1 traps at runtime.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(define (main) : i64
  (comptime (cast (% (ann -32768 : i16) (ann -1 : i16)) : i64)))