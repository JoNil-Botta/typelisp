;; A cleanup-owning mutex handle may not travel through a channel.
(import stdlib.thread)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (ti.Handle 0 "")]))

(import stdlib.sync)
(import (sync.mutex i64) as mi)
(import (sync.channel mi.Mutex) as cm)

(define (main) : i64
  (match (cm.create 1)
    [(cm.CreateErr _) 1]
    [(cm.CreateOk c)
      (with
        ([ch c cm.release])
        (match (cm.send (& ch) (mi.empty))
          [(cm.SendOk) 42]
          [(cm.SendCommittedPoisoned) 42]
          [(cm.SendErr _ _) 2]))]))