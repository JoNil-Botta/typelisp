;; #10967 variant 1: spawned tasks push into a global Vec via `&mut` without synchronization.
(import stdlib.thread)
(import stdlib.io)
(import stdlib.iterator)
(import stdlib.vector)
(import (vector.vector i64) as v64)
(import (thread.handle i64) as ti)

(define gv : v64.Vec
  (v64.new))

(define (fill) : i64
  (for [i (iterator.range 0 100)]
    (v64.push-ref! (&mut gv) i))
  0)

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (fill)))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) (io.panic "spawn")]))