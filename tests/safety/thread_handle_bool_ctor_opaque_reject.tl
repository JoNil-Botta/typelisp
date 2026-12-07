;; External construction of generated (thread.handle bool) Handle is rejected with E0221.
(import stdlib.thread)
(import (thread.handle bool) as thread_bool)

(define (main) : i64
  (match (thread_bool.join (thread_bool.Handle 1 ""))
    [(thread_bool.BoolJoinOk _) 0]
    [(thread_bool.BoolJoinErr _) 1]))