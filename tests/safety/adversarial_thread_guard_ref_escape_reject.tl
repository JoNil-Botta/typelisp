;; A borrow of a guard may not outlive the guard's with scope.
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

(define (peek [g : (& g mi.Guard)]) : (& g mi.Guard)
  g)

(define (main) : i64
  (match (mi.create 5)
    [(mi.CreateErr _) 1]
    [(mi.CreateOk m)
      (with
        ([mm m mi.release])
        (let
          [r (with ([g (mi.lock (& mm)) mi.unlock]) (peek (& g)))]
          (mi.get r)))]))