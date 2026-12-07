;; A Box from the sender's default arena has no spanning owner proof.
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
(import (sync.channel (Box i64)) as chb)

(define (main) : i64
  (match (chb.create 1)
    [(chb.CreateErr _) 1]
    [(chb.CreateOk c)
      (with
        ([ch c chb.release])
        (match (chb.send (& ch) (box 5))
          [(chb.SendOk) 42]
          [(chb.SendCommittedPoisoned) 42]
          [(chb.SendErr _ _) 2]))]))