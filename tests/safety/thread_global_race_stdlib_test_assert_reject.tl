;; Assertion reporting state in `stdlib.runtime` is guarded by the harness
;; output spinlock, which the checker cannot see, so a spawned task that
;; asserts stays rejected in both source and prebuilt `.tlci` modes.
(import stdlib.test)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (test.assert-true true "spawned assertion")
      42))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) 2]))