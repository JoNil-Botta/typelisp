;; #11467: a dropped (unjoined) worker that may rewind a captured atomic arena conflicts with every later allocation into it.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [k : i64
      (match (ti.spawn
        (lambda () : i64
          (with-escape owner (string.string-length (string.append "a" "b")))))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w) 0])]
    [t2 (in-arena owner (string.append "main" "-alloc"))]
    (+ k (string.string-length t2))))