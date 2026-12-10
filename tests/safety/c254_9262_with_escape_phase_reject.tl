;; #9262: with-escape on an atomic arena with an active phase token must still
;; require the atomic arena to be released when an unjoined thread handle exists.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    [p (arena.phase owner)]
    (let
      [_
        (ti.spawn
          (lambda () : i64
            (string-length text)))]
      unit)
    (with-escape owner (in-arena owner 42))))