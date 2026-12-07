;; External struct pattern match on generated (thread.handle i64) Handle is rejected with E0221.
(import stdlib.thread)
(import (thread.handle i64) as thread_i64)

(define (unpack [worker : thread_i64.Handle]) : i64
  (match worker
    [(thread_i64.Handle token _) token]))

(define (main) : i64
  0)