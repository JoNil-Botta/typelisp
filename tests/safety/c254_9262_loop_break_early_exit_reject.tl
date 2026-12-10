;; #9262: break exits loop leaving spawned handle unjoined, then destroy.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [i : i64 0]
    (while (< i 1)
      (match (ti.spawn
        (lambda () : i64
          (string-length (in-arena owner (string.append "owned" "-text")))))
        [(ti.I64SpawnErr _) (set! i 1)]
        [(ti.I64SpawnOk w) (break)]))
    (arena.destroy-safe! owner)
    42))