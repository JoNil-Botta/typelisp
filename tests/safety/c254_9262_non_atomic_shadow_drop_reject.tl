;; #9262: inner non-atomic shadow must not blind drop tracking for outer atomic owner.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    [spawn-res
      (ti.spawn
        (lambda () : i64
          (string-length text)))]
    (let
      [owner : i64 0]
      (let
        [_ spawn-res]
        (+ owner 0)))
    (arena.destroy-safe! owner)
    42))