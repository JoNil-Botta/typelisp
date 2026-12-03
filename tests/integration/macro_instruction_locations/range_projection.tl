(import stdlib.io)
(import stdlib.iterator)

(define (main) : i64
  (if (any? [item (iterator.range 0 (/ 42 (- (io.arg-count) 1)))]
    (= item 0))
    0
    1))