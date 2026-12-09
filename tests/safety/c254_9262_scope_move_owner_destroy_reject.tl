;; #9262: scope-crossing move of atomic arena owner (`owner1 -> owner2`) must
;; preserve unjoined-thread marks across the move and reject `destroy-safe!`.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner2
      (let
        [owner1 (arena.make-atomic)]
        [text (in-arena owner1 (string.append "owned" "-text"))]
        [h
          (ti.spawn
            (lambda () : i64
              (string-length text)))]
        owner1)]
    (arena.destroy-safe! owner2)
    42))
