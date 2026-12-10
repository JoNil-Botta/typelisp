;; #9262: with-bound atomic arena with a non-arena-ending cleanup must still
;; require release before with-escape rewinds it while a thread handle is live.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (noop-arena [a : (arena.Arena r)]) : unit
  unit)

(define (main) : i64
  (with
    ([owner (arena.make-atomic) noop-arena])
    (let
      [text (in-arena owner (string.append "owned" "-text"))]
      [h
        (ti.spawn
          (lambda () : i64
            (string-length text)))]
      (with-escape owner (in-arena owner 42)))))