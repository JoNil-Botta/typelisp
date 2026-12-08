;; External construction of ThreadI64Vec is rejected with E0221.
(import stdlib.thread)

(define (main) : i64
  (match (thread.join-i64-vec (thread.ThreadI64Vec 1 ""))
    [(thread.ThreadI64VecJoinOk _) 0]
    [(thread.ThreadI64VecJoinErr _) 1]))