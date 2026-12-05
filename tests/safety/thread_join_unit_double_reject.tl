;; Typed handles stay move-only: a second join of the same binding is rejected.
(import stdlib.thread)
(import (thread.handle (type unit)) as thread_unit)

(define (main) : i64
  (match (thread_unit.spawn
    (lambda () : unit
      unit))
    [(thread_unit.UnitSpawnErr _) 1]
    [(thread_unit.UnitSpawnOk worker)
      (let
        [_first-join (thread_unit.join worker)]
        (match (thread_unit.join worker)
          [(thread_unit.UnitJoinOk) 0]
          [(thread_unit.UnitJoinErr _) 2]))]))