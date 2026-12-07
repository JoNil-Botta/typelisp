;; A mutable view write beyond the view traps.
(define g : i64
  0)

(define (main) : i64
  (set! g 2)
  (let
    [a : (Array i64 8) (make-array i64 8)]
    [v (slice-mut-view a 0 2)]
    (set! (array-ref v g) 9)
    (array-ref a 2)))