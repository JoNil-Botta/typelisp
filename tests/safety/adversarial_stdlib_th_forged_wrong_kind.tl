;; #7063 adversarial stdlib: a String join on an i64 task token fails and the real join still succeeds.
(import stdlib.thread)
(import (thread.handle i64) as hi64)

(define (main) : i64
  (match (hi64.spawn
    (lambda () : i64
      40))
    [(hi64.I64SpawnOk h)
      (let
        [bad : i64
          (match (thread.join-string (thread.ThreadString h.token ""))
            [(thread.ThreadStringJoinOk s) 100]
            [(thread.ThreadStringJoinErr m) 2])]
        (+ bad (hi64.join-value-or (hi64.join h) -100)))]
    [(hi64.I64SpawnErr m) 1]))