;; Two overlapping mutable Slice views must not coexist.
(define (f [a : (&mut (Slice i64))] [b : (&mut (Slice i64))]) : i64
  (set! (array-ref a 1) 5)
  (array-ref b 0))

(define (main) : i64
  (let
    [xs : (Array i64 4) (array 1 2 3 4)]
    (f (slice-mut-view xs 0 2) (slice-mut-view xs 1 2))))