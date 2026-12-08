;; Regression: bounds_dom must NOT drop the OOB bounds check on `(array-ref arr i)`
;; when the loop is guarded by a narrow comparison `(< (cast i : u8) (cast len : u8))`.
(define (narrow-guarded-oob [arr : (& (Array i64 2))]) : i64
  (let
    [i : i64 0]
    [acc : i64 0]
    (while (< (cast i : u8) (cast (array-length arr) : u8))
      (set! acc (+ acc (array-ref arr i)))
      (set! i (+ i 256)))
    acc))

(define (main) : i64
  (let
    [a : (Array i64 2) (array 10 20)]
    (narrow-guarded-oob (& a))))