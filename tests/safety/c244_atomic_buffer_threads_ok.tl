;; With the storage sealed, both buffer widths still work from concurrent safe
;; tasks through the atomic API, and every update is kept (#10968).
(import stdlib.thread)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.atomic)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (io.panic "spawn failed")]))

(define wide : atomic.AtomicI64Buffer
  (atomic.i64-buffer 2))
(define narrow : atomic.AtomicI32Buffer
  (atomic.i32-buffer 3))

(define (bump) : i64
  (for [i (iterator.range 0 50000)]
    (atomic.atomic-i64-add! (& wide) 1 1)
    (atomic.atomic-i32-fetch-add! (& narrow) 2 (cast 1 : i32)))
  0)

(define (main) : i64
  (atomic.atomic-i64-store! (& wide) 0 7)
  (let
    [a
      (ok
        (ti.spawn
          (lambda () : i64
            (bump))))]
    [b
      (ok
        (ti.spawn
          (lambda () : i64
            (bump))))]
    (j a)
    (j b)
    (if (and
      (= (atomic.i64-buffer-length (& wide)) 2)
      (= (atomic.i32-buffer-length (& narrow)) 3)
      (= (atomic.atomic-i64-load (& wide) 0) 7)
      (= (atomic.atomic-i64-load (& wide) 1) 100000)
      (= (atomic.atomic-i32-load (& narrow) 2) (cast 100000 : i32)))
      42
      1)))
