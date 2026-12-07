;; External by-name fields pattern on generated (thread.handle bool) Handle is rejected with E0221.
(import stdlib.thread)
(import (thread.handle bool) as thread_bool)

(define (unpack [worker : (& worker thread_bool.Handle)]) : i64
  (match worker
    [(fields token) token]))

(define (main) : i64
  0)