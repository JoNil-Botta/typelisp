;; Narrow shr with a count in [width, 63]; operand from an if tail.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(define (main) : i64
  (comptime
    (cast
      (shr
        (if true
          (ann 1 : i32)
          (ann 2 : i32))
        40)
      : i64)))