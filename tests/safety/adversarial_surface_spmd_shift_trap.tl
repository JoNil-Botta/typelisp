;; A varying shift count reaching the width traps.
(define (main) : i64
  (let
    [out : (__tl_dyn-array i64) (__tl_make-array i64 70)]
    (foreach ([i : i64 0 70]) (set! (array-ref out i) (shl 1 i)))
    0))