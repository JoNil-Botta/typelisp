;; A default-arena vector may not be sent: the receiver would mutate the sender's storage.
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
(import stdlib.vector)
(import (vector.vector i64) as v64)
(import (sync.channel v64.Vec) as cv)

(define (main) : i64
  (match (cv.create 1)
    [(cv.CreateErr _) 1]
    [(cv.CreateOk c)
      (with
        ([ch c cv.release])
        (match (cv.send (& ch) (v64.new))
          [(cv.SendOk) 42]
          [(cv.SendCommittedPoisoned) 42]
          [(cv.SendErr _ _) 2]))]))