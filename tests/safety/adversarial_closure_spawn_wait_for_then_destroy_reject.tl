;; A timed wait does not release the task's atomic arena for destruction.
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
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.int->string 1234567890))]
    (match (ti.spawn
      (lambda () : i64
        (+ 32 (string.string-length text))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (ti.wait-for (& w) 0)
        (arena.destroy-safe! owner)
        (finish w)])))