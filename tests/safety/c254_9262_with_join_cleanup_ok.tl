;; #9262 positive control: with binding whose cleanup joins param 0 allows destroy.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (join-drop [w : ti.Handle]) : unit
  (match (ti.join w)
    [(ti.I64JoinOk _) unit]
    [(ti.I64JoinErr _) unit]))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (with ([w2 w join-drop]) unit)
        (arena.destroy-safe! owner)
        42])))