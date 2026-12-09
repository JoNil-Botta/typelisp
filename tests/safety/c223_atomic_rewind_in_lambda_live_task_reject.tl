;; #10939: lambda rewinding captured atomic arena phase with a live spawned task must be E0212.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.int->string 12))]
    [p (arena.phase owner)]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (lambda () : unit
          (arena.rewind-safe! p))
        0])))