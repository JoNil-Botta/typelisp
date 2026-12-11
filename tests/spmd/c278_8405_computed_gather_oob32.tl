;; Computed-index gather OOB trap in logical-lane order (#8405, 32-bit lanes):
;; lanes 0..4 are valid, lane 5 (high half of AVX2 8-lane gang) computes 77,
;; and lane 7 computes -3. Every mode must abort on lane 5 (index=77 length=16).
(define table : (Array i32 16)
  (array
    (cast 0 : i32)
    (cast 1 : i32)
    (cast 2 : i32)
    (cast 3 : i32)
    (cast 4 : i32)
    (cast 5 : i32)
    (cast 6 : i32)
    (cast 7 : i32)
    (cast 8 : i32)
    (cast 9 : i32)
    (cast 10 : i32)
    (cast 11 : i32)
    (cast 12 : i32)
    (cast 13 : i32)
    (cast 14 : i32)
    (cast 15 : i32)))

(define (main) : i64
  (let
    [ks : (Array i64 16) (array 0 1 2 3 4 38 5 -2 0 1 2 3 4 5 6 7)]
    [out : (Array i32 16) (make-array i32 16)]
    (foreach
      ([i : i64 0 16])
      (set! (array-ref out i) (array-ref table (+ (* (array-ref ks i) 2) 1))))
    (cast (array-ref out 0) : i64)))