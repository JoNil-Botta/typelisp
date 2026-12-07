;; A vector returned by a task is moved into it; the parent may not keep mutating the original.
(import stdlib.thread)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (ti.Handle 0 "")]))

(import stdlib.arena)
(import stdlib.vector)
(import (vector.vector i64) as v64)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [items : v64.Vec (in-arena owner (v64.new))]
    (v64.push-ref! (&mut items) 1)
    (match (thread.spawn-i64-vec
      (lambda () : v64.Vec
        items))
      [(ThreadI64VecSpawnErr _) 1]
      [(ThreadI64VecSpawnOk w)
        (v64.set-ref! (&mut items) 0 9)
        (match (thread.join-i64-vec w)
          [(ThreadI64VecJoinOk v) (v64.get (& v) 0 -1)]
          [(ThreadI64VecJoinErr _) 2])])))