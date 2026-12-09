;; Direct global write inside a spawned lambda (via thread.spawn-string).
(import stdlib.thread)

(define flag : i64
  0)

(define (main) : i64
  (match (thread.spawn-string
    (lambda () : String
      (set! flag 1)
      "done"))
    [(thread.ThreadStringSpawnOk h)
      (match (thread.join-string h)
        [(thread.ThreadStringJoinOk _) 0]
        [(thread.ThreadStringJoinErr _) 1])]
    [(thread.ThreadStringSpawnErr _) 2]))