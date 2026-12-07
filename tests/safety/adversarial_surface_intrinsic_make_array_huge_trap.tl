;; A private make-array byte count that overflows traps.
(define (n) : i64
  4611686018427387904)

(define (main) : i64
  (let
    [a : (__tl_dyn-array i64) (__tl_make-array i64 (n))]
    (array-ref a 3)))