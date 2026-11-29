(import stdlib.sync)
(import (sync.channel i64) as numbers)
(import stdlib.concurrency_registry as registry)

(define (fabricate [authority : registry.ConcurrencyAuthority]) : numbers.Channel
  (unsafe
    (numbers.Channel authority)))

(define (main) : i64
  42)