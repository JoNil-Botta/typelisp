;; Spawned tasks may safely call prebuilt stdlib helpers whose internal
;; implementation updates stdlib-owned globals (such as stdlib.test assertions).
(import stdlib.test)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (worker) : i64
  (test.assert-i64-eq (+ 20 22) 42 "stdlib helper call in spawned task")
  42)

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (worker)))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) 2]))