;; #9262: container-bound atomic arena (`Holder`) must reject `with-escape h.a`
;; while an unjoined thread handle using its allocations is live.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(defstruct Holder
  (:lifetimes r)
  (a (arena.Arena r)))

(define (main) : i64
  (let
    [h (Holder (arena.make-atomic))]
    [text (in-arena h.a (string.append "owned" "-text"))]
    [th
      (ti.spawn
        (lambda () : i64
          (string-length text)))]
    (with-escape h.a (in-arena h.a 42))))
