;; Only a bare literal on the left takes its f32 peer's type; an f64 literal
;; expression outside any f32 context is a type mismatch, as at runtime
;; (#10942).
(define (main) : i64
  (let
    [c : bool (comptime (> (+ (- 1.5 1.0) (ann 0.25 : f32)) (ann 0.0 : f32)))]
    (if c
      0
      1)))