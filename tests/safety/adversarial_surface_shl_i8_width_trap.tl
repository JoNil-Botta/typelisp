;; Shift counts are checked against the narrow operand width (i8).
(define g : i8
  0)

(define (main) : i64
  (set! g (cast 8 : i8))
  (cast (shl (cast 1 : i8) g) : i64))