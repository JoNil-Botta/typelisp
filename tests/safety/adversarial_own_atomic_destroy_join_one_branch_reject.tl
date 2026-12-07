;; Joining a task on only one branch does not release the atomic arena.
(import stdlib.thread)
(import stdlib.arena)
(import stdlib.string)
(import (thread.handle i64) as th)

(define (main) : i64
  (let
    [a (arena.make-atomic)]
    [t (in-arena a (string.int->string 12345))]
    (match (th.spawn
      (lambda () : i64
        (string.string-length (& t))))
      [(th.I64SpawnErr _) 1]
      [(th.I64SpawnOk w)
        (let
          [v : i64
            (if (> (string.string-length (& t)) 100)
              (match (th.join w)
                [(th.I64JoinOk v) v]
                [(th.I64JoinErr _) 2])
              0)]
          (arena.destroy-safe! a)
          v)])))