;; #9262: with binding with non-joining cleanup drops spawned handle unjoined.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (noop-drop [r : ti.SpawnResult]) : unit
  unit)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (with
      ([r
          (ti.spawn
            (lambda () : i64
              (string-length text)))
          noop-drop])
      unit)
    (arena.destroy-safe! owner)
    42))