;; A task's default-arena String may not be stored in a mutex other threads read.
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

(import stdlib.sync)
(import stdlib.string)
(import (sync.mutex String) as ms)

(define gm : ms.Mutex
  (match (ms.create "init")
    [(ms.CreateOk m) m]
    [(ms.CreateErr _) (ms.empty)]))

(define (main) : i64
  (j
    (ok
      (ti.spawn
        (lambda () : i64
          (with
            ([g (ms.lock (& gm)) ms.unlock])
            (let
              [old (ms.replace! g (string.append "task-" "allocated"))]
              0))))))
  (with
    ([g (ms.lock (& gm)) ms.unlock])
    (let
      [s (ms.replace! g "x")]
      (if (string.eq s "task-allocated")
        42
        1))))