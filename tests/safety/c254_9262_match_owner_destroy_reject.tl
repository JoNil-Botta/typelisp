;; #9262: match-bound atomic arena must reject destroy-safe! while an unjoined
;; thread handle spawned on its allocations was dropped.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (match (arena.make-atomic)
    [owner
      (let
        [text (in-arena owner (string.append "owned" "-text"))]
        (match (ti.spawn
          (lambda () : i64
            (string-length text)))
          [(ti.I64SpawnOk _) unit]
          [(ti.I64SpawnErr _) unit])
        (arena.destroy-safe! owner)
        42)]))