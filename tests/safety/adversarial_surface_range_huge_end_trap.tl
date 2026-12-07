;; A range up to i64 max still bounds-checks each index.
(import stdlib.iterator)

(define g : i64
  0)

(define (main) : i64
  (set! g 9223372036854775807)
  (let
    [a : (Array i64 4) (array 1 2 3 4)]
    [s : i64 0]
    (for [i (iterator.range 0 g)]
      (set! s (+ s (array-ref a i))))
    s))