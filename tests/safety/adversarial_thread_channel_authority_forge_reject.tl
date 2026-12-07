;; A channel authority cannot be forged outside its generated module.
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

(define gc : ci.Channel
  (match (ci.create 4)
    [(ci.CreateOk c) c]
    [(ci.CreateErr _) (ci.Channel (registry.ConcurrencyAuthority (box 0)))]))

(define (main) : i64
  (let
    [a
      (ok
        (ti.spawn
          (lambda () : i64
            (match (ci.send (& gc) 42)
              [(ci.SendOk) 0]
              [_ 1]))))]
    (j a)
    (match (ci.recv (& gc))
      [(ci.RecvOk v) v]
      [_ 3])))