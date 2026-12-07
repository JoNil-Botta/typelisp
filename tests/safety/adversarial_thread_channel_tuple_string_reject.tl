;; A tuple holding a default-arena String may not cross threads.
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
(import stdlib.string)
(import (sync.channel (Tuple i64 String)) as ct)

(define (main) : i64
  (match (ct.create 1)
    [(ct.CreateErr _) 1]
    [(ct.CreateOk c)
      (with
        ([ch c ct.release])
        (match (ct.send (& ch) (tuple 1 (string.append "a" "b")))
          [(ct.SendOk) 42]
          [(ct.SendCommittedPoisoned) 42]
          [(ct.SendErr _ _) 2]))]))