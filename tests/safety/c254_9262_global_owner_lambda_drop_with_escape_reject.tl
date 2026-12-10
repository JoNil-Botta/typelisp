;; #9262: zero-capture lambda spawning a dropped thread on module-global atomic
;; arena `g-owner` must poison `g-owner` against `with-escape g-owner`.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(define (main) : i64
  (let
    [f
      (lambda () : unit
        (let
          [text (in-arena g-owner (string.append "owned" "-text"))]
          [th
            (ti.spawn
              (lambda () : i64
                (string-length text)))]
          unit))]
    (f)
    (with-escape g-owner (in-arena g-owner 42))))