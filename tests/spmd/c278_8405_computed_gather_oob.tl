;; Computed-index gather OOB trap in logical-lane order (#8405, 64-bit lanes):
;; lane 1 computes 99 (OOB) and lane 3 computes -9 (also OOB) in one full gang.
;; Scalar, AVX2, and AVX-512 must all check logical lanes in order before the
;; hardware gather and abort on lane 1 (index=99 length=16).
(define table : (Array f64 16)
  (array 0.0 1.0 2.0 3.0 4.0 5.0 6.0 7.0 8.0 9.0 10.0 11.0 12.0 13.0 14.0 15.0))

(define (main) : i64
  (let
    [ks : (Array i64 16) (array 0 49 1 -5 2 3 4 5 0 1 2 3 4 5 6 7)]
    [out : (Array f64 16) (make-array f64 16)]
    (foreach
      ([i : i64 0 16])
      (set! (array-ref out i) (array-ref table (+ (* (array-ref ks i) 2) 1))))
    (cast (array-ref out 0) : i64)))