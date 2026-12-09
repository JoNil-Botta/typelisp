;; #10967 variant 2: spawned tasks increment a global i64 counter without synchronization.
(import stdlib.thread)
(import stdlib.io)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define counter : i64
  0)

(define (bump) : i64
  (for [_ (iterator.range 0 100)]
    (+= counter 1))
  0)

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (bump)))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) (io.panic "spawn")]))