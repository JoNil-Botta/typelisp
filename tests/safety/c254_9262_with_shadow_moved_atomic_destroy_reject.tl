;; #9262: shadowing a moved unbranded atomic arena binding with an ordinary arena in with must not bypass operand rejection.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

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
      ([a owner arena.destroy-safe!] [a (arena.make) arena.destroy-safe!])
      42)))