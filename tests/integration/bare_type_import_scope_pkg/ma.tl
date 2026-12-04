(import stdlib.vector)
(import (vector.vector i64))

(define (count) : i64
  (let
    [v : Vec (new)]
    (push! v 40)
    (get (& v) 0 0)))