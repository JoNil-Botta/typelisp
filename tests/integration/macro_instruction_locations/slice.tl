(import outer)
(import stdlib.io)

(define (main) : i64
  (let
    [data : (Array i64 2) (array 7 11)]
    [divisor : i32 (cast (* 100 (- (io.arg-count) 1)) : i32)]
    (array-ref (outer.ratio-slice (& data) divisor) 0)))