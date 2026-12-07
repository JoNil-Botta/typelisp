;; i16 minimum remainder by -1 traps.
(define g : i16
  0)

(define (main) : i64
  (set! g (cast -1 : i16))
  (cast (% (cast -32768 : i16) g) : i64))