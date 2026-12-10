;; #9262: lambda capturing arena-allocated `text` and dropping a spawned thread
;; handle must poison the enclosing atomic arena against `destroy-safe!`.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    [f
      (lambda () : unit
        (match (ti.spawn
          (lambda () : i64
            (string-length text)))
          [(ti.I64SpawnErr _) unit]
          [(ti.I64SpawnOk _) unit]))]
    (f)
    (arena.destroy-safe! owner)
    42))