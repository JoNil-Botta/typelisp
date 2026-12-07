;; External construction of ThreadBoxI64 is rejected with E0221.
(import stdlib.thread)

(define (main) : i64
  (match (thread.join-box-i64 (thread.ThreadBoxI64 1 ""))
    [(thread.ThreadBoxI64JoinOk _) 0]
    [(thread.ThreadBoxI64JoinErr _) 1]))