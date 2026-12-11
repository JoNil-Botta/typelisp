;; #11467: a bare-annotated atomic arena owner rewound by a worker cannot be allocated into until join.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (with-escape owner (string.string-length (string.append "a" "b")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [t2 (in-arena owner (string.append "main" "-alloc"))]
          (+ (string.string-length t2) (ti.join-value-or (ti.join w) -1)))])))