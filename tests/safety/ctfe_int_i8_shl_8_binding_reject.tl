;; i8 shl by its width; operand is a let binding typed from its initializer.
;; Runtime traps here, so CTFE must reject it with a located diagnostic.
(define (main) : i64
  (comptime
    (cast
      (let
        [x (ann 1 : i8)]
        (shl x 8))
      : i64)))