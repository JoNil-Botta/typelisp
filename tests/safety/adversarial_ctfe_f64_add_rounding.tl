;; Adversarial CTFE differential (#7063, #7863): 0.1 + 0.2 rounds identically.
;; A `(comptime ...)` fold and the same expression over globals must produce
;; identical IEEE-754 bits.
(import stdlib.math)

(define ga : f64
  (ann 0.1 : f64))
(define gb : f64
  (ann 0.2 : f64))

(define (main) : i64
  (let
    [c : f64 (comptime (+ (ann 0.1 : f64) (ann 0.2 : f64)))]
    [r : f64 (+ ga gb)]
    (if (and
      (= (math.f64-to-bits c) (math.f64-to-bits r))
      (= (math.f64-to-bits c) (ann 4599075939470750516 : u64)))
      42
      1)))