;; #9262: dropped unjoined handle then :invalidate helper call on atomic arena.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (release [owner : (arena.Arena r) (:invalidate r)]) : unit
  (arena.destroy-safe! owner))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [text (in-arena owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string-length text)))
      [(ti.I64SpawnErr _) unit]
      [(ti.I64SpawnOk _) unit])
    (release owner)
    42))