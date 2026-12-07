;; A function value (here writing a global) is not a channel payload.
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

(define counter : i64
  0)

(define (bump) : i64
  (set! counter (+ counter 1))
  counter)

(import (sync.channel (-> i64)) as chf)

(define (main) : i64
  (match (chf.create 1)
    [(chf.CreateErr _) 1]
    [(chf.CreateOk c)
      (with
        ([ch c chf.release])
        (match (chf.send (& ch) bump)
          [(chf.SendOk) 42]
          [(chf.SendCommittedPoisoned) 42]
          [(chf.SendErr _ _) 2]))]))