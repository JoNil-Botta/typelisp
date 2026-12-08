;; A negative private make-array length traps.
(define (n) : i64
  -5)

(define (main) : i64
  (let
    [a : (__tl_dyn-array i64) (__tl_make-array i64 (n))]
    (array-length a)))