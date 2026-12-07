;; A struct holding a default-arena String may not cross threads.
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

(defstruct Msg
  (n i64)
  (s String))

(import (sync.channel Msg) as chm)

(define (main) : i64
  (match (chm.create 1)
    [(chm.CreateErr _) 1]
    [(chm.CreateOk c)
      (with
        ([ch c chm.release])
        (match (chm.send (& ch) (Msg 1 (string.append "a" "b")))
          [(chm.SendOk) 42]
          [(chm.SendCommittedPoisoned) 42]
          [(chm.SendErr _ _) 2]))]))