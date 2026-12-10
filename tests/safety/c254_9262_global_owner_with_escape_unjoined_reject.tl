;; #9262: module-global atomic arena must reject `with-escape g-owner` while a
;; live unjoined thread handle still uses its allocations.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(define (main) : i64
  (let
    [text (in-arena g-owner (string.append "owned" "-text"))]
    [th
      (ti.spawn
        (lambda () : i64
          (string-length text)))]
    (with-escape g-owner (in-arena g-owner 42))))