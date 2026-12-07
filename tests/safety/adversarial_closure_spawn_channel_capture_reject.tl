;; A spawned task cannot capture a cleanup-owning channel.
(import stdlib.arena)
(import stdlib.sync)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import (sync.channel i64) as ic)

(define (main) : i64
  (match (ic.create 1)
    [(ic.CreateErr _) 1]
    [(ic.CreateOk co)
      (with
        ([ch co ic.release])
        (match (ti.spawn
          (lambda () : i64
            (match (ic.send (& ch) 42)
              [(ic.SendOk) 0]
              [_ 1])))
          [(ti.I64SpawnErr _) 2]
          [(ti.I64SpawnOk w)
            (ti.join w)
            (match (ic.recv (& ch))
              [(ic.RecvOk v) v]
              [_ 4])]))]))