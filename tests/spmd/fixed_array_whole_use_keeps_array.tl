;; A fixed array used whole inside a `foreach` body keeps the array binding
;; (#8346): here it is also borrowed as `(& table)` for a call, so the body is
;; not given a Slice view where the callee expects the array. AVX2 and AVX-512
;; report the ordinary shape diagnostic. Scalar mode and the SSE2 fallback
;; both exit 23.
(define table : (Array i64 8)
  (array 10 11 12 13 14 15 16 17))

(define (first [t : (& t (Array i64 8))]) : i64
  (array-ref t 0))

(define (main) : i64
  (let
    [out : (Array i64 8) (make-array i64 8)]
    (foreach
      ([i : i64 0 8])
      (set! (array-ref out i) (+ (array-ref table i) (first (& table)))))
    (array-ref out 3)))