;; Adversarial CTFE differential (#7063, #7863): neg 0.0 yields -0.0 bits.
;; A `(comptime ...)` fold and the same expression over globals must produce
;; identical IEEE-754 bits.
(import stdlib.math)

(define ga : f64
  (ann 0.0 : f64))
(define gb : f64
  (ann 1.0 : f64))

(define (main) : i64
  (let
    [c : f64 (comptime (* (neg (ann 0.0 : f64)) (ann 1.0 : f64)))]
    [r : f64 (* (neg ga) gb)]
    (if (and
      (= (math.f64-to-bits c) (math.f64-to-bits r))
      (= (math.f64-to-bits c) (ann 9223372036854775808 : u64)))
      42
      1)))