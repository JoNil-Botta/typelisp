;; Binding a typed handle moves it; the original cannot be waited on after.
(import stdlib.thread)

(define (main) : i64
  (match (thread.spawn-string
    (lambda () : String
      "done"))
    [(thread.ThreadStringSpawnErr _) 1]
    [(thread.ThreadStringSpawnOk worker)
      (let
        [moved : thread.ThreadString worker]
        (thread.wait-for-string (& worker) 0)
        (match (thread.join-string moved)
          [(thread.ThreadStringJoinOk _) 0]
          [(thread.ThreadStringJoinErr _) 2]))]))