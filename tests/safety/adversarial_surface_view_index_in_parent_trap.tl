;; A view index beyond the view traps even when inside the parent.
(define g : i64
  0)

(define (main) : i64
  (set! g 3)
  (let
    [a : (Array i64 8) (array 1 2 3 4 5 6 7 8)]
    [v (slice-view a 1 2)]
    (array-ref v g)))