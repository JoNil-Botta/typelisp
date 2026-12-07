;; slice-split-at-mut rejects a negative split point at runtime.
(define g : i64
  0)

(define (main) : i64
  (set! g -1)
  (let
    [a : (Array i64 4) (array 1 2 3 4)]
    [v (slice-mut-view a 0 4)]
    [h (slice-split-at-mut v g)]
    (array-ref (tuple-ref h 1) 0)))