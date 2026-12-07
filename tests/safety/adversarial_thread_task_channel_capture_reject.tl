;; A task may not capture a cleanup-owning channel.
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
(import (sync.channel i64) as ci)

(define (main) : i64
  (match (ci.create 1)
    [(ci.CreateErr _) 1]
    [(ci.CreateOk c)
      (j
        (ok
          (ti.spawn
            (lambda () : i64
              (match (ci.send (& c) 1)
                [(ci.SendOk) 0]
                [_ 1])
              (ci.release c)
              0))))]))