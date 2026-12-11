;; #11467: a worker that rewinds a phase of a captured atomic arena conflicts with the spawner's allocation into it until join.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (let
          [ph (arena.phase owner)]
          [junk (in-arena owner (string.append "w" "-junk"))]
          (arena.rewind-safe! ph)
          0)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [t2 (in-arena owner (string.append "main" "-alloc"))]
          (+ (string.string-length t2) (ti.join-value-or (ti.join w) -1)))])))