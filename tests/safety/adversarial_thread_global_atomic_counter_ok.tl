;; Two tasks increment through atomic adds; both are joined before the read.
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

(import stdlib.atomic)

(define gab : atomic.AtomicI64Buffer
  (atomic.i64-buffer 1))

(define (bump) : unit
  (for [i (iterator.range 0 100000)]
    (atomic.atomic-i64-add! (& gab) 0 1)))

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
    (if (= (atomic.atomic-i64-load (& gab) 0) 200000)
      42
      1)))