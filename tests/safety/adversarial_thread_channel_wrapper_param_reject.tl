;; Sending a String parameter through a helper still needs an owner proof.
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
(import (sync.channel String) as cs)

(define (snd [ch : (& ch cs.Channel)] [v : String]) : bool
  (match (cs.send ch v)
    [(cs.SendOk) true]
    [(cs.SendCommittedPoisoned) true]
    [(cs.SendErr _ _) false]))

(define (main) : i64
  (match (cs.create 1)
    [(cs.CreateErr _) 1]
    [(cs.CreateOk c)
      (with
        ([ch c cs.release])
        (if (snd (& ch) (string.append "heap-" "string"))
          42
          2))]))