;; #9262: shadowing an atomic arena phase token with an ordinary phase token in with must not bypass rejection.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [ord : arena.Arena (arena.make)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (let
      [_
        (ti.spawn
          (lambda () : i64
            (string-length text)))]
      unit)
    (with
      ([p (arena.phase owner) arena.rewind-safe!]
        [p (arena.phase ord) arena.rewind-safe!])
      unit)
    42))