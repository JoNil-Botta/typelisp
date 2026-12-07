;; A guard is consumed by unlock; reading through it afterwards is rejected.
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

(define (main) : i64
  (match (mi.create 5)
    [(mi.CreateErr _) 1]
    [(mi.CreateOk m)
      (with
        ([mm m mi.release])
        (let
          [g (mi.lock (& mm))]
          (mi.unlock g)
          (mi.get g)))]))