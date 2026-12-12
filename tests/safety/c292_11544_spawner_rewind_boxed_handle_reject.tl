;; #11544: the spawner cannot rewind an atomic arena whose worker's handle moved into
;; a Box.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [ph (arena.phase owner)]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length (in-arena owner (string.append "wo" "rk")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [_b (box w)]
          (arena.rewind-safe! ph)
          42)])))