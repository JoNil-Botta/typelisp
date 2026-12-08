(import stdlib.thread)
(import (thread.handle (type unit)) as thread_unit)

(define (thread-safe-unit-join-ok? [thread : thread_unit.Handle]) : bool
  (match (thread_unit.join thread)
    [(UnitJoinOk) true]
    [(UnitJoinErr _) false]))

(define (thread-safe-unit-run) : i64
  (let
    [base : i64 40]
    (match (thread_unit.spawn
      (lambda () : unit
        ;; lint-allow: identical-if-branches -- the condition reads the capture
        (if (= (+ base 2) 42)
          unit
          unit)))
      [(UnitSpawnErr _) 3]
      [(UnitSpawnOk worker)
        (if (thread-safe-unit-join-ok? worker)
          42
          4)])))

(define (main) : i64
  (thread-safe-unit-run))