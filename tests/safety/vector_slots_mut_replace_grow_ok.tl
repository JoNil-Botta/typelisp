;; `slots-mut` lets safe code replace a vector's backing with a shorter one;
;; `grow` still copies no more than that backing holds (#10945).
(import stdlib.vector)
(import (vector.vector i64) as ivec)

(define (main) : i64
  (let
    [v : ivec.Vec (ivec.with-capacity 8)]
    [w : ivec.Vec (ivec.with-capacity 4)]
    [index : i64 0]
    (begin
      (while (< index 4)
        (ivec.push! w 777)
        (set! index (+ index 1)))
      (set! index 0)
      (while (< index 6)
        (ivec.push! v 1)
        (set! index (+ index 1)))
      (set! (deref (ivec.slots-mut (&mut v))) (__tl_make-array i64 4))
      (ivec.grow (&mut v))
      (if (= (ivec.get (& v) 5 0) 777)
        13
        (+ (ivec.get (& v) 5 0) 42)))))