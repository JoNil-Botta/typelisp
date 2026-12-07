;; External struct pattern match on ThreadString is rejected with E0221.
(import stdlib.thread)

(define (unpack [worker : thread.ThreadString]) : i64
  (match worker
    [(thread.ThreadString token _) token]))

(define (main) : i64
  0)