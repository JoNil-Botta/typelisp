;; The i32 minimum dividend comes from a let tail.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(define (main) : i64
  (comptime
    (cast
      (/
        (let
          [m : i32 (ann -2147483648 : i32)]
          m)
        (ann -1 : i32))
      : i64)))