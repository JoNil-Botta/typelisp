;; #9262 local (direct match twin): local handle leaves match arm scope unjoined, then destroy.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (let
      [code : i64
        (match (ti.spawn
          (lambda () : i64
            (string-length text)))
          [(ti.I64SpawnErr _) 1]
          [(ti.I64SpawnOk w) 42])]
      (arena.destroy-safe! owner)
      code)))