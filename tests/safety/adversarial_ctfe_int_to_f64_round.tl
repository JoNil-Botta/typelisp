;; Adversarial CTFE differential (#7063, #7863): u64 max and i64 max round to the same f64.
;; A `(comptime ...)` fold and the runtime conversion must produce identical bits.
(import stdlib.math)

(define gu : u64
  (ann 18446744073709551615 : u64))
(define gi : i64
  9223372036854775807)

(define (main) : i64
  (let
    [cu : f64 (comptime (cast (ann 18446744073709551615 : u64) : f64))]
    [ci : f64 (comptime (cast (ann 9223372036854775807 : i64) : f64))]
    (if (and
      (= (math.f64-to-bits cu) (math.f64-to-bits (cast gu : f64)))
      (= (math.f64-to-bits ci) (math.f64-to-bits (cast gi : f64)))
      (= cu (ann 1.8446744073709552e19 : f64)))
      42
      1)))