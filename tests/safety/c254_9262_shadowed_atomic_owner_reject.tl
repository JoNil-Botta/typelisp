;; #9262: inner same-named atomic arena must not divert marks from outer owner.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (let
      [owner : arena.Arena (arena.make-atomic)]
      (let
        [_
          (ti.spawn
            (lambda () : i64
              (string-length text)))]
        unit))
    (arena.destroy-safe! owner)
    42))