;; A zero-push loop whose body also writes a local whose address escaped as a
;; raw pointer: the rewrite to `zeroed` must keep the loop, so the write is read
;; back through the pointer after it: 4 + 7 = 11 at every opt level.
(import stdlib.vector)
(import (vector.vector i64) as iv)

(define (fill [n : i64]) : i64
  (let
    [acc : i64 0]
    [p : (MutPtr i64)
      (unsafe
        (ptr-addr-of acc))]
    [v : iv.Vec (iv.with-capacity n)]
    [i : i64 0]
    (while (< i n)
      (iv.push-ref! (&mut v) 0)
      (set! acc 7)
      (set! i (+ i 1)))
    (+
      (iv.len (& v))
      (unsafe
        (ptr-read p)))))

(define (main) : i64
  (fill 4))