;; The u16 operand comes from a match tail.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(define (main) : i64
  (comptime
    (cast
      (shl
        (match 0
          [_ (ann 1 : u16)])
        16)
      : i64)))