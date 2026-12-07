;; The unit task family rejects a default-arena Box capture.
(import stdlib.thread)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (ti.Handle 0 "")]))

(import (thread.handle unit) as tu)

(define (main) : i64
  (let
    [b : (Box i64) (box 5)]
    (match (tu.spawn
      (lambda () : unit
        (let
          [x (deref b)]
          unit)))
      [(tu.UnitSpawnErr _) 1]
      [(tu.UnitSpawnOk w)
        (match (tu.join w)
          [(tu.UnitJoinOk) 42]
          [(tu.UnitJoinErr _) 3])])))