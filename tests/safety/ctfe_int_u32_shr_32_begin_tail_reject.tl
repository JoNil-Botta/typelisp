;; u32 shr by its width; operand from a begin tail.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(define (main) : i64
  (comptime
    (cast
      (shr
        (begin
          0
          (ann 7 : u32))
        32)
      : i64)))