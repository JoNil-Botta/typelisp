;; Registering a raw entry as a typed task publishes caller-chosen cells.
(import stdlib.thread)

(define (worker [value : i64]) : i64
  value)

(define (main) : i64
  (match (thread.task-spawn worker thread.task-kind-string 4096 0)
    [(thread.ThreadTaskSpawnOk _) 0]
    [(thread.ThreadTaskSpawnErr _) 1]))