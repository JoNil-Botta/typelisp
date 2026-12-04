;; The token-level task adapters trust their kind argument: safe code must use
;; the typed join wrappers.
(import stdlib.thread)

(define (main) : i64
  (match (thread.task-join 1025 thread.task-kind-i64)
    [(thread.ThreadTaskJoinOk value _ _) value]
    [(thread.ThreadTaskJoinErr _) 1]))