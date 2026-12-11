;; #11544: a worker cannot capture an arena of unknown owner for a worker of its own.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (mk) : arena.Arena
  (arena.make-atomic))

(define (main) : i64
  (let
    [s (mk)]
    (match (ti.spawn
      (lambda () : i64
        (match (ti.spawn
          (lambda () : i64
            (with-escape s (string.string-length (string.append "a" "b")))))
          [(ti.I64SpawnErr _) 1]
          [(ti.I64SpawnOk v) (ti.join-value-or (ti.join v) -1)])))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (string.string-length (in-arena s (string.append "ma" "in")))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))