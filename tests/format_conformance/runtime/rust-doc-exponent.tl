(import stdlib.io)

(define (main) : i64
  (io.print "{0:.1$e}" 12345 (cast 3 : i64))
  (io.print "{0:.1$e}" 12355 (cast 3 : i64))
  0)