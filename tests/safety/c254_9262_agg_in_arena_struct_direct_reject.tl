;; #9262 agg (direct match twin): handle stored into in-arena struct, then destroy.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(defstruct Holder
  (w ti.Handle))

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
          [b (in-arena owner (Holder w))]
          (arena.destroy-safe! owner)
          42)])))