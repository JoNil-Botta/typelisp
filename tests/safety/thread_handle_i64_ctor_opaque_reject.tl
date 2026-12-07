;; External construction of generated (thread.handle i64) Handle is rejected with E0221 even inside unsafe.
(import stdlib.thread)
(import (thread.handle i64) as thread_i64)

(define (main) : i64
  (match (thread_i64.join
    (unsafe
      (thread_i64.Handle 1 "")))
    [(thread_i64.I64JoinOk value) value]
    [(thread_i64.I64JoinErr _) 1]))