;; A task may not capture a closure value, even one with only Copy captures.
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

(define (main) : i64
  (let
    [x : i64 42]
    [f
      (lambda () : i64
        x)]
    (j
      (ok
        (ti.spawn
          (lambda () : i64
            (f)))))))