;; External construction of ThreadString is rejected with E0221 even inside unsafe.
(import stdlib.thread)

(define (main) : i64
  (match (thread.join-string
    (unsafe
      (thread.ThreadString 1 "")))
    [(thread.ThreadStringJoinOk _) 0]
    [(thread.ThreadStringJoinErr _) 1]))