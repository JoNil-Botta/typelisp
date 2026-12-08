;; A comparison retypes only a bare literal on the left, so an f64 literal
;; expression compared with an f32 value is a type mismatch, as at runtime
;; (#10942).
(define (main) : i64
  (let
    [c : bool (comptime (< (- 1.5 1.0) (ann 0.25 : f32)))]
    (if c
      0
      1)))