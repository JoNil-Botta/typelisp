;; Native integration smoke for computed varying-i64 gathers (#8405):
;; direct map + inlined helper over buffer, Slice, and fixed array across
;; empty/sub-gang/full/multi-gang/partial-tail lengths.
(import stdlib.math)

(define table-f64 : (Array f64 16)
  (array
    0.5
    1.0
    1.5
    2.0
    2.5
    3.0
    3.5
    4.0
    -0.5
    -1.0
    -1.5
    -2.0
    -2.5
    -3.0
    -3.5
    -4.0))

(define (helper-bits-f64 [x : f64]) : f64
  (let
    [bits : u64 (math.f64-to-bits x)]
    [idx : i64
      (cast (bit-and (shr bits (cast 45 : u64)) (cast 15 : u64)) : i64)]
    (array-ref table-f64 idx)))

(define (gather-buf-i64
  [src : (& src (__tl_dyn-array i64))]
  [ks : (& ks (__tl_dyn-array i64))]
  [out : (&mut out (__tl_dyn-array i64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (array-ref src (+ (* (array-ref ks i) 2) 1)))))

(define (gather-helper-f64
  [xs : (& xs (__tl_dyn-array f64))]
  [out : (&mut out (__tl_dyn-array f64))]
  [n : i64]) : unit
  (foreach
    ([i : i64 0 n])
    (set! (array-ref out i) (helper-bits-f64 (array-ref xs i)))))

(define (main) : i64
  (let
    [cap : i64 19]
    [sizes : (Array i64 6) (array 0 3 4 8 9 17)]
    [src : (__tl_dyn-array i64) (__tl_make-array i64 16)]
    [ks : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
    [xs : (__tl_dyn-array f64) (__tl_make-array f64 cap)]
    [out-i64 : (__tl_dyn-array i64) (__tl_make-array i64 cap)]
    [out-f64 : (__tl_dyn-array f64) (__tl_make-array f64 cap)]
    [k : i64 0]
    [si : i64 0]
    (while (< k 16)
      (set! (array-ref src k) (+ 100 (* k 7)))
      (+= k 1))
    (while (< si (array-length sizes))
      (let
        [n : i64 (array-ref sizes si)]
        (set! k 0)
        (while (< k cap)
          (set!
            (array-ref ks k)
            (if (< k n)
              (% (+ (* k 3) 1) 7)
              9999))
          (set!
            (array-ref xs k)
            (math.f64-from-bits
              (shl (cast (% (+ (* k 5) 2) 16) : u64) (cast 45 : u64))))
          (set! (array-ref out-i64 k) -1)
          (set! (array-ref out-f64 k) -99.0)
          (+= k 1))
        (gather-buf-i64 (& src) (& ks) (&mut out-i64) n)
        (gather-helper-f64 (& xs) (&mut out-f64) n)
        (set! k 0)
        (while (< k n)
          (when
            (!=
              (array-ref out-i64 k)
              (array-ref src (+ (* (array-ref ks k) 2) 1)))
            (return 1))
          (when
            (!=
              (math.f64-to-bits (array-ref out-f64 k))
              (math.f64-to-bits (helper-bits-f64 (array-ref xs k))))
            (return 2))
          (+= k 1)))
      (+= si 1))
    42))