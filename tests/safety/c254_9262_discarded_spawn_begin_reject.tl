;; #9262: unused spawn return value discarded in begin, then destroy atomic arena.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (begin
      (ti.spawn
        (lambda () : i64
          (string-length text)))
      (arena.destroy-safe! owner)
      42)))