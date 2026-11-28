(import stdlib.sync)
(import stdlib.concurrency_registry as registry)
(import (sync.mutex (Array i64 2)) as m)

(define (bad [guard : (& m.Guard)]) : i64
  (registry.concurrency-token-address (& guard.grant)))

(define (main) : i64
  0)