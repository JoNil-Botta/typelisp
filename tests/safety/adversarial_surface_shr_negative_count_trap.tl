;; A negative shift count traps.
(define g : i64
  0)

(define (main) : i64
  (set! g -1)
  (shr 1024 g))