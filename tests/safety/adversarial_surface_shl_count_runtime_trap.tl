;; A runtime shift count equal to the width traps.
(define g : i64
  0)

(define (main) : i64
  (set! g 64)
  (shl 1 g))