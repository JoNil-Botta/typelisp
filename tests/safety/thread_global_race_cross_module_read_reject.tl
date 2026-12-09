;; Cross-module read of a mutable foreign module global from a spawned task is rejected.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import thread_global_race_cross_mod as m)

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      m.shared))
    [(ti.I64SpawnOk h)
      (m.bump!)
      (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) 2]))