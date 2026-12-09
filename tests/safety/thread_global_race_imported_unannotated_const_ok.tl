;; Unannotated read-only Sync globals imported from another module are allowed
;; in spawned tasks without being misclassified as `<unknown>`.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import thread_global_race_cross_mod as m)

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (cast m.unannotated-const : i64)))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) 2]))