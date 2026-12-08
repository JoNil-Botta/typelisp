;; External .token read on generated (thread.handle bool) Handle is rejected with E0221.
(import stdlib.thread)
(import (thread.handle bool) as thread_bool)

(define (peek [worker : (& worker thread_bool.Handle)]) : i64
  worker.token)

(define (main) : i64
  0)