;; External .token read on ThreadBoxI64 is rejected with E0221.
(import stdlib.thread)

(define (peek [worker : (& worker thread.ThreadBoxI64)]) : i64
  worker.token)

(define (main) : i64
  0)