;; #11544: the spawner rewinding a bare alias of an owner may rewind the owner a worker allocates in.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length (in-arena owner (string.append "wo" "rk")))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [c : arena.Arena owner]
          [n (with-escape c (string.string-length (string.append "a" "b")))]
          (+ n (ti.join-value-or (ti.join w) -1)))])))