;; #9262: shadowing an atomic arena owner in a later with binding must not bypass atomic rewind rejection.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (nop [x : i64]) : unit
  unit)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (let
      [_
        (ti.spawn
          (lambda () : i64
            (string-length text)))]
      unit)
    (with
      ([p (arena.phase owner) arena.rewind-safe!] [owner 0 nop])
      (+ owner 0))))