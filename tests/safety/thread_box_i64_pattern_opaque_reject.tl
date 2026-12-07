;; External struct pattern match on ThreadBoxI64 is rejected with E0221.
(import stdlib.thread)

(define (unpack [worker : thread.ThreadBoxI64]) : i64
  (match worker
    [(thread.ThreadBoxI64 token _) token]))

(define (main) : i64
  0)