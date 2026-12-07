;; A task may not capture a cleanup-owning mutex.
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
(import (sync.mutex i64) as mi)

(define (main) : i64
  (match (mi.create 0)
    [(mi.CreateErr _) 1]
    [(mi.CreateOk m)
      (j
        (ok
          (ti.spawn
            (lambda () : i64
              (with ([g (mi.lock (& m)) mi.unlock]) (mi.add! g 1))
              (mi.release m)
              0))))]))