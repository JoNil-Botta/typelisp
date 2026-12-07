;; A named function is not a direct lambda, so its captures (and global writes) cannot be checked at spawn.
(import stdlib.thread)
(import stdlib.io)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (io.panic "spawn failed")]))

(define counter : i64
  0)

(define (task) : i64
  (for [i (iterator.range 0 200000)]
    (set! counter (+ counter 1)))
  0)

(define (main) : i64
  (let
    [a (ok (ti.spawn task))]
    [b (ok (ti.spawn task))]
    (j a)
    (j b)
    (if (= counter 400000)
      42
      1)))