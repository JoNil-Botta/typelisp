(import stdlib.thread)

;; lint-allow: unused-import
(import stdlib.string)

(define (main) : i64
  (match (thread.spawn-string
    (lambda () : String
      "done"))
    [(ThreadStringSpawnErr _) 1]
    [(ThreadStringSpawnOk worker)
      (let
        [_first-join (thread.join-string worker)]
        (match (thread.join-string worker)
          [(ThreadStringJoinOk text) (string-length text)]
          [(ThreadStringJoinErr _) 2]))]))