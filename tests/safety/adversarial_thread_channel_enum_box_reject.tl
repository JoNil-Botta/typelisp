;; An enum payload holding a default-arena Box may not cross threads.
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

(defenum E
  (A i64)
  (B (Box i64)))

(import (sync.channel E) as ce)

(define (main) : i64
  (match (ce.create 1)
    [(ce.CreateErr _) 1]
    [(ce.CreateOk c)
      (with
        ([ch c ce.release])
        (match (ce.send (& ch) (B (box 3)))
          [(ce.SendOk) 42]
          [(ce.SendCommittedPoisoned) 42]
          [(ce.SendErr _ _) 2]))]))