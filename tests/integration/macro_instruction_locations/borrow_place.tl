(import outer)
(import stdlib.io)

(define (main) : i64
  (let
    [data : (Array i64 2) (array 7 11)]
    (outer.read-place (array-ref data (/ 42 (- (io.arg-count) 1))))))