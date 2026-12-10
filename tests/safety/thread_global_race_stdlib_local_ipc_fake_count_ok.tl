;; `stdlib.local_ipc_fake/fake-count` is an atomic counter, so concurrent `new` calls
;; issue distinct contexts. The fixture rows themselves are not Sync, so the
;; workers call `new` in a test-only `unsafe` block. Eight workers start
;; together, each takes sixteen contexts, and every context in 0..127 must be
;; issued exactly once.
(import stdlib.atomic)
(import stdlib.iterator)
(import stdlib.local_ipc_fake as lf)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define workers : i64
  8)
(define per-worker : i64
  16)
(define ready : atomic.AtomicI64Buffer
  (atomic.i64-buffer 1))
(define issued : atomic.AtomicI64Buffer
  (atomic.i64-buffer 128))

(define (worker) : i64
  (atomic.atomic-i64-add! (& ready) 0 1)
  (while (< (atomic.atomic-i64-load (& ready) 0) workers)
    unit)
  (for [_ (iterator.range 0 per-worker)]
    (let
      [context : i64
        (unsafe
          (lf.new))]
      (when (or (< context 0) (>= context 128)) (return 1))
      (atomic.atomic-i64-add! (& issued) context 1)))
  0)

;; Spawn `n` workers that stay live together, then join them all.
(define (fan [n : i64]) : i64
  (if (= n 0)
    0
    (match (ti.spawn
      (lambda () : i64
        (worker)))
      [(ti.I64SpawnOk h)
        (let
          [rest : i64 (fan (- n 1))]
          (+ rest (ti.join-value-or (ti.join h) 1)))]
      [(ti.I64SpawnErr _) 1])))

(define (main) : i64
  (when (!= (fan workers) 0) (return 1))
  (for [context (iterator.range 0 128)]
    (when (!= (atomic.atomic-i64-load (& issued) context) 1) (return 2)))
  42)