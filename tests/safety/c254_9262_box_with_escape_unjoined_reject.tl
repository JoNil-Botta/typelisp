;; #9262: box-wrapped atomic arena must reject `with-escape (deref b)` while an
;; unjoined thread handle using its allocations is live.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [b (box (arena.make-atomic))]
    [text (in-arena (deref b) (string.append "owned" "-text"))]
    [th
      (ti.spawn
        (lambda () : i64
          (string-length text)))]
    (with-escape (deref b) (in-arena (deref b) 42))))
