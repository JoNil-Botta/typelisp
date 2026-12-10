;; #9262 agg (direct match twin): handle stored into tuple, then destroy.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n : i64 42]
          [t (tuple w n)]
          (arena.destroy-safe! owner)
          (tuple-ref t 1))])))