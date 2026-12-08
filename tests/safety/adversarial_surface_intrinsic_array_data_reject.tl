;; __tl_array-data requires an unsafe context.
(define (main) : i64
  (let
    [a : (Array i64 2) (array 1 2)]
    [p (__tl_array-data a)]
    0))