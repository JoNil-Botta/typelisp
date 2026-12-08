;; An f64 variable is not retyped by an f32 peer: as at runtime, adding it to
;; an f32 value is a type mismatch (#10942).
(define (main) : i64
  (let
    [c : f32
      (comptime
        (let
          [k 0.5]
          (+ k (ann 0.25 : f32))))]
    (if (> c 0.0)
      0
      1)))