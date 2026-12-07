;; External .token read on generated (thread.handle i64) Handle is rejected with E0221.
(import stdlib.thread)
(import (thread.handle i64) as thread_i64)

(define (peek [worker : (& worker thread_i64.Handle)]) : i64
  worker.token)

(define (main) : i64
  0)