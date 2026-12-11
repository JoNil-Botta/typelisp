;; #11467: a worker that with-escapes a captured atomic arena makes the spawner's allocation into it a conflicting use until join.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (rewind-it [a : arena.Arena]) : i64
  (with-escape a (string.string-length (string.append "xx" "yy"))))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (with-escape owner (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [t2 (in-arena owner (string.append "main" "-alloc"))]
          [n (string.string-length t2)]
          (+ n (ti.join-value-or (ti.join w) -1)))])))