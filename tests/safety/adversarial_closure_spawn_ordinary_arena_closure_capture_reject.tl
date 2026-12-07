;; A spawned task cannot capture a closure built in an ordinary arena.
(import stdlib.arena)
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.string)

(define (finish [w : ti.Handle]) : i64
  (match (ti.join w)
    [(ti.I64JoinOk v) v]
    [(ti.I64JoinErr _) 2]))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make)]
    [n : i64 42]
    [inner : (-> i64)
      (in-arena
        owner
        (lambda () : i64
          n))]
    (match (ti.spawn
      (lambda () : i64
        (inner)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w) (finish w)])))