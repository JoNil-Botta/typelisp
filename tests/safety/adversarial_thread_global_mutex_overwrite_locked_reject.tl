;; Overwriting a global mutex while its guard is live is rejected.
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

(define gm : mi.Mutex
  (match (mi.create 0)
    [(mi.CreateOk m) m]
    [(mi.CreateErr _) (mi.empty)]))

(define (main) : i64
  (with ([g (mi.lock (& gm)) mi.unlock]) (set! gm (mi.empty)) (mi.add! g 1))
  42)