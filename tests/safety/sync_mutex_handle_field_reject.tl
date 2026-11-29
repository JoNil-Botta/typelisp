(import stdlib.sync)
(import stdlib.concurrency_registry as registry)
(import (sync.mutex (Array i64 2)) as m)

(define (bad [mutex : (& m.Mutex)]) : i64
  (registry.concurrency-authority-token (& mutex.authority)))

(define (main) : i64
  0)