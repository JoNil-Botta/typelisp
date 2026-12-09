;; Read-only global `arena.Arena` is non-Sync and rejected when accessed by a spawned task.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define ga : arena.Arena
  (arena.make))

(define (work) : i64
  (in-arena
    ga
    (let
      [s : String (string.append "a" "b")]
      (string.string-length s))))

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (work)))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) 2]))