(import stdlib.sync)
(import stdlib.concurrency_registry as registry)
(import (sync.mutex (Array i64 2)) as m)

(define (bad [grant : (Box i64)]) : m.Guard
  (m.Guard grant))

(define (main) : i64
  0)