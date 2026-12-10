;; #9262: handle moved into uncalled closure, then destroy atomic arena.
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
          [f
            (lambda () : i64
              (ti.join-value-or (ti.join w) -1))]
          (arena.destroy-safe! owner)
          42)])))