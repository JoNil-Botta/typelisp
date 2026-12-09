;; Code outside stdlib/atomic cannot reach the storage behind an atomic buffer,
;; so a racing plain read-modify-write of an atomic slot is rejected (#10968).
(import stdlib.thread)
(import stdlib.iterator)
(import stdlib.atomic)
(import (thread.handle i64) as ti)

(define gab : atomic.AtomicI64Buffer
  (atomic.i64-buffer 1))

(define (bump) : i64
  (for [i (iterator.range 0 100000)]
    (set! (array-ref gab.slots 0) (+ (array-ref gab.slots 0) 1)))
  0)

(define (go) : ti.Handle
  (match (ti.spawn
    (lambda () : i64
      (bump)))
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (ti.Handle 0 "")]))

(define (main) : i64
  (let
    [a (go)]
    [b (go)]
    (ti.join-value-or (ti.join a) 0)
    (ti.join-value-or (ti.join b) 0)
    (if (= (atomic.atomic-i64-load (& gab) 0) 200000)
      42
      1)))
