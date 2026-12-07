;; spawn-i64-vec rejects a default-arena vector capture.
(import stdlib.thread)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (ti.Handle 0 "")]))

(import stdlib.vector)
(import (vector.vector i64) as v64)

(define (main) : i64
  (let
    [items : v64.Vec (v64.new)]
    (match (thread.spawn-i64-vec
      (lambda () : v64.Vec
        items))
      [(ThreadI64VecSpawnErr _) 1]
      [(ThreadI64VecSpawnOk w)
        (match (thread.join-i64-vec w)
          [(ThreadI64VecJoinOk _) 42]
          [(ThreadI64VecJoinErr _) 3])])))