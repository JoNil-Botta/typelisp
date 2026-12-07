;; i8 minimum divided by -1 traps.
(define g : i8
  0)

(define (main) : i64
  (set! g (cast -1 : i8))
  (cast (/ (cast -128 : i8) g) : i64))