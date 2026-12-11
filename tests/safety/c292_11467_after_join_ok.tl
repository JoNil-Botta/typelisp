;; #11467: accept: the spawner allocates into the atomic arena a worker rewinds only after joining it; allocations from before the spawn stay valid.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [pre (in-arena owner (string.append "pre" "-spawn"))]
    (match (ti.spawn
      (lambda () : i64
        (with-escape owner (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [joined (ti.join-value-or (ti.join w) -1)]
          [t2 (in-arena owner (string.append "main" "-alloc"))]
          (if (and
            (= joined 2)
            (= (string.string-length t2) 10)
            (= (string.string-length pre) 9))
            42
            2))])))