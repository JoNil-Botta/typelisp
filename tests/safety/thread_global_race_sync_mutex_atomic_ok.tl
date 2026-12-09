;; Spawned tasks may safely use global Mutex, AtomicI64Buffer, and explicit
;; `unsafe` atomics, even when `main` has an unrelated lambda mutating a global.
(import stdlib.atomic)
(import stdlib.io)
(import stdlib.sync)
(import stdlib.thread)
(import (sync.mutex i64) as mi)
(import (thread.handle i64) as ti)

(define gm : mi.Mutex
  (match (mi.create 0)
    [(mi.CreateOk m) m]
    [(mi.CreateErr _) (mi.empty)]))
(define gab : atomic.AtomicI64Buffer
  (atomic.i64-buffer 1))
(define raw-word : i64
  0)
(define main-only : i64
  0)

(define (task-work) : i64
  (with ([g (mi.lock (& gm)) mi.unlock]) (mi.add! g 20) unit)
  (atomic.atomic-i64-add! (& gab) 0 12)
  (unsafe
    (atomic-fetch-add! (ptr-addr-of raw-word) 10))
  0)

(define (main) : i64
  (let
    [local-mutator : (-> unit)
      (lambda () : unit
        (set! main-only 1))]
    (local-mutator)
    (match (ti.spawn
      (lambda () : i64
        (task-work)))
      [(ti.I64SpawnOk h)
        (ti.join-value-or (ti.join h) 0)
        (let
          [m-val : i64 (with ([g (mi.lock (& gm)) mi.unlock]) (mi.get g))]
          [a-val : i64 (atomic.atomic-i64-load (& gab) 0)]
          [r-val : i64
            (unsafe
              (atomic-load (ptr-addr-of raw-word)))]
          (if (and (= main-only 1) (= (+ m-val (+ a-val r-val)) 42))
            42
            1))]
      [(ti.I64SpawnErr _) (io.panic "spawn")])))