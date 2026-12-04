;; A forged raw Thread cannot be laundered into a generated typed handle.
(import stdlib.thread)
(import (thread.handle i64) as thread_i64)

(define (main) : i64
  (match (thread_i64.join (thread_i64.Handle (thread.Thread 0 0 0 "") ""))
    [(thread_i64.I64JoinOk value) value]
    [(thread_i64.I64JoinErr _) 1]))