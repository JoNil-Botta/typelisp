;; Private dynamic-buffer reads are bounds-checked.
(define (main) : i64
  (let
    [a : (__tl_dyn-array i64) (__tl_make-array i64 4)]
    (__tl_array-ref a 9)))