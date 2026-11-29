;; Publishing a reserved raw slot requires unsafe even with an existing lease.
(import stdlib.sync)
(import stdlib.concurrency_registry as registry)

(define (publish [lease : registry.ConcurrencyLease]) : bool
  (sync.channel-commit lease true 0))

(define (main) : i64
  42)