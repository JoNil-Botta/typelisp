;; A u8 shift count of 200 traps on an i64 operand.
(define g : u8
  0)

(define (main) : i64
  (set! g (cast 200 : u8))
  (shl 1 g))