;; An if of f64 literals compared with an f32 value is a type mismatch, as at
;; runtime (#10942).
(define (main) : i64
  (let
    [c : bool
      (comptime
        (<
          (if true
            0.5
            0.25)
          (ann 0.25 : f32)))]
    (if c
      0
      1)))