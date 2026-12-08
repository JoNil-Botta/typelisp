;; #10921: i8 minimum / -1 traps at runtime.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(define (main) : i64
  (comptime (cast (/ (cast -128 : i8) (cast -1 : i8)) : i64)))