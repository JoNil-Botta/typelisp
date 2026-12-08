;; External .token read on generated (thread.handle (type unit)) Handle is rejected with E0221.
(import stdlib.thread)
(import (thread.handle (type unit)) as thread_unit)

(define (peek [worker : (& worker thread_unit.Handle)]) : i64
  worker.token)

(define (main) : i64
  0)