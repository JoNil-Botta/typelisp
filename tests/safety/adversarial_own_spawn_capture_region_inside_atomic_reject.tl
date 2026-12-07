;; A spawn must not capture a with-arena value made inside an atomic in-arena.
(import stdlib.thread)
(import stdlib.arena)
(import stdlib.string)
(import (thread.handle i64) as th)

(define (main) : i64
  (let
    [a (arena.make-atomic)]
    (in-arena
      a
      (with-arena
        r
        (let
          [t : String (string.int->string 12345)]
          (match (th.spawn
            (lambda () : i64
              (string.string-length (& t))))
            [(th.I64SpawnErr _) 1]
            [(th.I64SpawnOk w)
              (match (th.join w)
                [(th.I64JoinOk v) v]
                [(th.I64JoinErr _) 2])]))))))