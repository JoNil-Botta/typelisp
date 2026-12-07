;; A mutable and a shared Slice view must not overlap.
(define (main) : i64
  (let
    [xs : (Array i64 4) (array 1 2 3 4)]
    [mv : (&mut xs (Slice i64)) (slice-mut-view xs 0 2)]
    [sv : (& xs (Slice i64)) (slice-view xs 1 2)]
    (set! (array-ref mv 1) 50)
    (array-ref sv 0)))