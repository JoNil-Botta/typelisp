;; #9262: immutable borrow of temporary spawn rvalue drops thread handle unjoined.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (peek [r : (& ti.SpawnResult)]) : i64
  0)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (let
      [_ : i64
        (peek
          (&
            (ti.spawn
              (lambda () : i64
                (string-length text)))))]
      (arena.destroy-safe! owner)
      42)))