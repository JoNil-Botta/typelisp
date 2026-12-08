;; Spawning in a loop may not move the same owner into every task.
(import stdlib.thread)
(import stdlib.io)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (io.panic "spawn failed")]))

(import stdlib.arena)
(import stdlib.vector)
(import (vector.vector i64) as v64)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [items : v64.Vec (in-arena owner (v64.new))]
    [total : i64 0]
    (v64.push-ref! (&mut items) 0)
    (for [k (iterator.range 0 2)]
      (let
        [a
          (ok
            (ti.spawn
              (lambda () : i64
                (for [i (iterator.range 0 200000)]
                  (v64.set-ref! (&mut items) 0 (+ 1 (v64.get (& items) 0 0))))
                (v64.get (& items) 0 0))))]
        (set! total (+ total (j a)))))
    total))