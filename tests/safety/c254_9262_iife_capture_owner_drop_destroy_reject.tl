;; #9262: IIFE capturing atomic arena `owner` directly, allocating in it, and
;; leaving a spawned thread handle unjoined must reject `destroy-safe!`.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    ((lambda () : unit
        (let
          [text : String (in-arena owner (string.append "owned" "-text"))]
          [th
            (ti.spawn
              (lambda () : i64
                (string-length text)))]
          unit)))
    (arena.destroy-safe! owner)
    42))