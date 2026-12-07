;; External struct pattern match on generated (thread.handle (type unit)) Handle is rejected with E0221.
(import stdlib.thread)
(import (thread.handle (type unit)) as thread_unit)

(define (unpack [worker : thread_unit.Handle]) : i64
  (match worker
    [(thread_unit.Handle token _) token]))

(define (main) : i64
  0)