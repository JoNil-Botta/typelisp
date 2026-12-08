;; A comptime f64 value used at f32 is rejected when its binary32 rounding is
;; non-finite instead of lowering to a wrong value (#10942).
(define (main) : i64
  (let
    [c : f32 (comptime 1e40)]
    (if (> c 0.0)
      0
      1)))