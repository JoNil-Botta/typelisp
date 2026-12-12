;; #11544: a worker may rewind and destroy an arena it makes itself.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (let
          [k (arena.make-atomic)]
          [ph (arena.phase k)]
          [t (in-arena k (string.append "a" "b"))]
          [n (string.string-length (& t))]
          (arena.rewind-safe! ph)
          (arena.destroy-safe! k)
          (+ n (string.string-length (in-arena owner (string.append "c" "d")))))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w) (+ 38 (ti.join-value-or (ti.join w) -1))])))