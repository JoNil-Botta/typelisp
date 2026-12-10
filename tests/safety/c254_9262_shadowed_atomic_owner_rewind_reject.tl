;; #9262: inner same-named atomic arena must not bypass outer owner rewind release checks.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    [phase : arena.ArenaPhase (arena.phase owner)]
    (let
      [_
        (ti.spawn
          (lambda () : i64
            (string-length text)))]
      unit)
    (let
      [owner (arena.make-atomic)]
      (arena.rewind-safe! phase)
      (arena.destroy-safe! owner))
    42))