(import outer)
(import stdlib.io)

(define (main) : i64
  (let
    [data : (Array i64 2) (array 7 11)]
    [index : i64
      (if (= (io.arg-count) 1)
        (+ 42 (io.arg-count))
        1)]
    (outer.read-place (array-ref data index))))