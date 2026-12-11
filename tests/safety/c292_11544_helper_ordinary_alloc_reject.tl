;; #11544: a helper may return an ordinary arena, so even a worker that only allocates cannot capture it.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (mk) : arena.Arena
  (arena.make))

(define (main) : i64
  (let
    [s (mk)]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length (in-arena s (string.append "wo" "rk")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n (string.string-length (in-arena s (string.append "ma" "in")))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))