;; Adversarial CTFE differential (#7063, #7863): f64 -> f32 casts round identically.
;; A `(comptime ...)` fold and the runtime cast must produce identical binary32 bits.
(import stdlib.math)

(define gx : f64
  0.1)

(define (main) : i64
  (let
    [c : f32 (comptime (cast (ann 0.1 : f64) : f32))]
    [r : f32 (cast gx : f32)]
    (if (and
      (= (math.f32-to-bits c) (math.f32-to-bits r))
      (= (math.f32-to-bits c) (ann 1036831949 : u32)))
      42
      1)))