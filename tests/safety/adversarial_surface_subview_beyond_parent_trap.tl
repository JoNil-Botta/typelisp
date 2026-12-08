;; A subview cannot widen past its parent view.
(define g : i64
  0)

(define (main) : i64
  (set! g 2)
  (let
    [a : (Array i64 8) (array 1 2 3 4 5 6 7 8)]
    [v (slice-view a 1 2)]
    [w (slice-view v 1 g)]
    (array-ref w 1)))