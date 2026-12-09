;; A forged public `len` cannot make `grow` copy past the old backing
;; (#10945): the copy is bounded by the backing's own length, so the
;; neighbouring vector's 777 is never read.
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.with-capacity 4)]
    [w : ivec.Vec (ivec.with-capacity 4)]
    (ivec.push! w 777)
    (ivec.push! v 1)
    (set! v.len 8)
    (ivec.grow (&mut v))
    (if (= (ivec.get (& v) 4 0) 777)
      13
      42)))