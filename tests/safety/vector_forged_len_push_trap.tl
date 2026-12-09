;; A push after a forged negative `len` traps instead of writing before
;; the backing (#10945).
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.with-capacity 4)]
    (set! v.len -1)
    (ivec.push! v 7)
    0))