;; Adversarial CTFE differential (#7063, #7863): f64 max minus 1.0 is f64 max.
;; A `(comptime ...)` fold and the same expression over globals must produce
;; identical IEEE-754 bits.
(import stdlib.math)

(define ga : f64
  (ann 1.7976931348623157e308 : f64))
(define gb : f64
  (ann 1.0 : f64))

(define (main) : i64
  (let
    [c : f64 (comptime (- (ann 1.7976931348623157e308 : f64) (ann 1.0 : f64)))]
    [r : f64 (- ga gb)]
    (if (and
      (= (math.f64-to-bits c) (math.f64-to-bits r))
      (= (math.f64-to-bits c) (ann 9218868437227405311 : u64)))
      42
      1)))