;; An index that wrapped negative traps.
(define g : i64
  0)

(define (main) : i64
  (set! g 9223372036854775807)
  (let
    [a : (Array i64 4) (array 1 2 3 4)]
    (array-ref a (+ g 3))))