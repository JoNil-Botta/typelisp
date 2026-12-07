;; u8 division by zero traps.
(define g : u8
  0)

(define (main) : i64
  (cast (/ (cast 5 : u8) g) : i64))