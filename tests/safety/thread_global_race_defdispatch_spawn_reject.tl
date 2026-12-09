;; `defdispatch` must not alias a safe thread spawn function.
(import stdlib.thread)

(defdispatch sneaky (scalar stdlib.thread/spawn-string))

(define (main) : i64
  (match (sneaky
    (lambda () : String
      "hi"))
    [(thread.StringSpawnOk h)
      (let
        [_ (thread.join-string-or (thread.join-string h) "")]
        0)]
    [(thread.StringSpawnErr _) 1]))