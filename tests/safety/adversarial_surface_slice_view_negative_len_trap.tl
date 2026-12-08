;; A negative slice-view length traps.
(define g : i64
  0)

(define (main) : i64
  (set! g -2)
  (let
    [a : (Array i64 4) (array 1 2 3 4)]
    [v (slice-view a 3 g)]
    (length v)))