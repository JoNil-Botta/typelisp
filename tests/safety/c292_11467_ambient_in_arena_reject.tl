;; #11467: a worker that may rewind the atomic arena the spawner allocates in implicitly (enclosing in-arena) cannot start.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (in-arena
      owner
      (match (ti.spawn
        (lambda () : i64
          (with-escape owner (string.string-length (string.append "a" "b")))))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [t2 (string.append "main" "-alloc")]
            (+ (string.string-length t2) (ti.join-value-or (ti.join w) -1)))]))))