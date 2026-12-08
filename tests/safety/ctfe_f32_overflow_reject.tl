;; Compile-time f32 arithmetic rounds each result to binary32, so an overflow
;; is rejected as non-finite instead of folding to a wrong value (#10942).
(define (main) : i64
  (let
    [c : f32 (comptime (* (ann 1e20 : f32) (ann 1e20 : f32)))]
    (if (> c 0.0)
      0
      1)))