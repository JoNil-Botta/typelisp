;; #9262: dropped unjoined handle then rewind-safe! on atomic arena phase.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    [phase : arena.ArenaPhase (arena.phase owner)]
    (match (ti.spawn
      (lambda () : i64
        (string-length text)))
      [(ti.I64SpawnErr _) unit]
      [(ti.I64SpawnOk _) unit])
    (arena.rewind-safe! phase)
    42))