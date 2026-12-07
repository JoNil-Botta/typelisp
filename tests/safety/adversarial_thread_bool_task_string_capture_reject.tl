;; The bool task family checks captures like the i64 family.
(import stdlib.thread)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (ti.Handle 0 "")]))

(import (thread.handle bool) as tb)
(import stdlib.string)

(define (main) : i64
  (let
    [t : String (string.append "a" "b")]
    (match (tb.spawn
      (lambda () : bool
        (= (string-length t) 2)))
      [(tb.BoolSpawnErr _) 1]
      [(tb.BoolSpawnOk w)
        (match (tb.join w)
          [(tb.BoolJoinOk v)
            (if v
              42
              2)]
          [(tb.BoolJoinErr _) 3])])))