;; Publishing raw fields into a thread task row is an unsafe adapter step.
(import stdlib.concurrency_registry as registry)

(define (main) : i64
  (registry.concurrency-publish-resource
    1025
    registry.concurrency-family-thread
    6
    0
    4096
    4096
    4
    4096
    0
    0)
  0)