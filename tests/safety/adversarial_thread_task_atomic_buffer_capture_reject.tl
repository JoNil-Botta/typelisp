;; A default-arena atomic buffer has no owner proof for a task capture.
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

(import stdlib.atomic)

(define (main) : i64
  (let
    [b : atomic.AtomicI64Buffer (atomic.i64-buffer 1)]
    (j
      (ok
        (ti.spawn
          (lambda () : i64
            (atomic.atomic-i64-add! (& b) 0 1)
            42))))))