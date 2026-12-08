;; Literals under an f32 annotation are f32 at every operation, so an
;; intermediate overflow is rejected even when the f64 result would be finite
;; (#10942).
(define (main) : i64
  (let
    [c : f32 (comptime (ann (/ (* 1e30 1e30) 1e30) : f32))]
    (if (> c 0.0)
      0
      1)))