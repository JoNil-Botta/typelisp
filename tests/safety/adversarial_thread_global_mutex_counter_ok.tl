;; Two tasks increment through a mutex; both are joined before the read.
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
(import (sync.mutex i64) as mi)

(define gm : mi.Mutex
  (match (mi.create 0)
    [(mi.CreateOk m) m]
    [(mi.CreateErr _) (mi.empty)]))

(define (bump) : unit
  (for [i (iterator.range 0 20000)]
    (with ([g (mi.lock (& gm)) mi.unlock]) (mi.add! g 1) unit)))

(define (main) : i64
  (let
    [a
      (ok
        (ti.spawn
          (lambda () : i64
            (bump)
            0)))]
    [b
      (ok
        (ti.spawn
          (lambda () : i64
            (bump)
            0)))]
    (j a)
    (j b)
    (with
      ([g (mi.lock (& gm)) mi.unlock])
      (if (= (mi.get g) 40000)
        42
        1))))