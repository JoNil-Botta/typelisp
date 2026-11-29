(import stdlib.sync)

(defstruct Point
  (x i64)
  (y i64))

(defenum Payload
  (Points (Array Point 3))
  (Label String))

(import (sync.channel Payload) as queue)
(import (sync.mutex Payload) as cell)

(define (main) : i64
  0)