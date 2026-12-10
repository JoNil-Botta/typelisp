;; #9262 probe: unjoined handle dropped via `_`, then destroy atomic arena.
(import stdlib.thread)
(import stdlib.iterator)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (let
      [code : i64
        (match (ti.spawn
          (lambda () : i64
            (let
              [s : i64 0]
              (for [k (iterator.range 0 1000)]
                (set! s (+ s 1)))
              (+ (string-length text) (- s s)))))
          [(ti.I64SpawnErr _) 1]
          [(ti.I64SpawnOk _) 42])]
      (arena.destroy-safe! owner)
      code)))