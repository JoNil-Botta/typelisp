(import stdlib.sync)
(import stdlib.concurrency_registry as registry)
(import (sync.mutex (Array i64 2)) as m)

(define (bad [auth : registry.ConcurrencyAuthority]) : m.Mutex
  (m.Mutex auth))

(define (main) : i64
  0)