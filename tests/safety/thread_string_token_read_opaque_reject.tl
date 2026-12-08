;; External .token read on ThreadString is rejected with E0221.
(import stdlib.thread)

(define (peek [worker : (& worker thread.ThreadString)]) : i64
  worker.token)

(define (main) : i64
  0)