;; #11467: accept: the spawner allocates into an atomic arena a live worker uses but never rewinds.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length (in-arena owner (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [t2 (in-arena owner (string.append "main" "-alloc"))]
          [n (string.string-length t2)]
          (if (= (+ n (ti.join-value-or (ti.join w) -1)) 12)
            42
            2))])))