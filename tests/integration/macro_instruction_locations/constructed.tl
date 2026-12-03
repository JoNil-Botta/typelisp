(import outer)
(import stdlib.io)

(define (main) : i64
  (outer.constructed-ratio (- (io.arg-count) 1)))