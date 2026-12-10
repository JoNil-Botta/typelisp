;; #9262: shadowing a with-bound atomic arena with a later ordinary arena must not bypass atomic destroy rejection.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (nop [x : i64]) : unit
  unit)

(define (main) : i64
  (with
    ([owner (arena.make-atomic) arena.destroy-safe!]
      [_u
        (let
          [text : String (in-arena owner (string.append "owned" "-text"))]
          (let
            [_
              (ti.spawn
                (lambda () : i64
                  (string-length text)))]
            0))
        nop]
      [owner (arena.make) arena.destroy-safe!])
    42))