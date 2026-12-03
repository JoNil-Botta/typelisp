(import stdlib.format)

(define (main) : i64
  (let
    [p
      (unsafe
        (int->ptr 1 : (Ptr i64)))]
    [pair (tuple p true)]
    (unsafe
      (format.format "{:?}" pair))
    0))