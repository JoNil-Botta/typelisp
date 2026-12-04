;; The token-level task adapters trust their kind argument: safe code must use
;; the typed wait wrappers.
(import stdlib.thread)

(define (main) : i64
  (match (thread.task-wait-for 1025 thread.task-kind-string 0)
    [(thread.ThreadWaitReady) 0]
    [_ 1]))