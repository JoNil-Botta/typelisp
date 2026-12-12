;; #11544: the spawner cannot rewind an atomic arena while the second of two workers
;; allocating in it is unjoined.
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
      [(ti.I64SpawnOk w1)
        (match (ti.spawn
          (lambda () : i64
            (string.string-length (in-arena owner (string.append "wo" "rk")))))
          [(ti.I64SpawnErr _) 1]
          [(ti.I64SpawnOk w2)
            (let
              [_ (ti.join w1)]
              (arena.rewind-safe! ph)
              (ti.join-value-or (ti.join w2) -1))])])))