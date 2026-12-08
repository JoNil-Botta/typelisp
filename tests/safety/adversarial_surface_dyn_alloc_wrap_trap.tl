;; A private buffer whose byte count wraps to zero traps.
(define g : i64
  0)

(define (main) : i64
  (set! g 2305843009213693952)
  (let
    [a : (__tl_dyn-array i64) (__tl_make-array i64 g)]
    (set! (array-ref a 1000) 5)
    (array-ref a 1000)))