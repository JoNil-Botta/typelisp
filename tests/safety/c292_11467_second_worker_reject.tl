;; #11467: a second worker allocating into an atomic arena a live worker may rewind fails closed.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (with-escape owner (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n : i64
            (match (ti.spawn
              (lambda () : i64
                (string.string-length (in-arena owner (string.append "x" "y")))))
              [(ti.I64SpawnErr _) 0]
              [(ti.I64SpawnOk w2) (ti.join-value-or (ti.join w2) -1)])]
          (+ n (ti.join-value-or (ti.join w) -1)))])))