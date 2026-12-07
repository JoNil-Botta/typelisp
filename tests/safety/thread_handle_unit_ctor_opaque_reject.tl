;; External construction of generated (thread.handle (type unit)) Handle is rejected with E0221.
(import stdlib.thread)
(import (thread.handle (type unit)) as thread_unit)

(define (main) : i64
  (match (thread_unit.join (thread_unit.Handle 1 ""))
    [(thread_unit.UnitJoinOk) 0]
    [(thread_unit.UnitJoinErr _) 1]))