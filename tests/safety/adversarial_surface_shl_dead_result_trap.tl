;; A shift whose result is unused still traps.
(define g : i64
  0)

(define (main) : i64
  (set! g 70)
  (let
    [x (shl 1 g)]
    0))