;; External .token read on ThreadI64Vec is rejected with E0221.
(import stdlib.thread)

(define (peek [worker : (& worker thread.ThreadI64Vec)]) : i64
  worker.token)

(define (main) : i64
  0)