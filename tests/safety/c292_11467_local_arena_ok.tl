;; #11467: accept: a worker rewinding its own local atomic arena does not conflict with the spawner's allocation into the captured one.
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
          [mine (arena.make-atomic)]
          [k (string.string-length (in-arena owner (string.append "a" "b")))]
          (+
            k
            (with-escape mine (string.string-length (string.append "c" "d")))))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [t2 (in-arena owner (string.append "main" "-alloc"))]
          [n (string.string-length t2)]
          (if (= (+ n (ti.join-value-or (ti.join w) -1)) 14)
            42
            2))])))