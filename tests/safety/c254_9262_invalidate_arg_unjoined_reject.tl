;; #9262: :invalidate call whose later argument spawns and drops an unjoined handle.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (release [owner : (arena.Arena r) (:invalidate r)] [extra : i64]) : i64
  (arena.destroy-safe! owner)
  extra)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [text (in-arena owner (string.append "owned" "-text"))]
    (release
      owner
      (begin
        (match (ti.spawn
          (lambda () : i64
            (string-length text)))
          [(ti.I64SpawnErr _) unit]
          [(ti.I64SpawnOk _) unit])
        42))))