;; External by-name fields pattern on ThreadI64Vec is rejected with E0221.
(import stdlib.thread)

(define (unpack [worker : (& worker thread.ThreadI64Vec)]) : i64
  (match worker
    [(fields token) token]))

(define (main) : i64
  0)