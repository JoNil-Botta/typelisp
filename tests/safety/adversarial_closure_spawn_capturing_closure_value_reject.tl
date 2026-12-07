;; A spawned task cannot capture another capturing closure value.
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
    [n : i64 41]
    [inner : (-> i64)
      (lambda () : i64
        (+ n 1))]
    (match (ti.spawn
      (lambda () : i64
        (inner)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w) (finish w)])))