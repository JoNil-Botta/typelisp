;; A closure that spawns a task capturing an owner can run only once.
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
    (v64.push-ref! (&mut items) 0)
    (let
      [mk
        (lambda () : ti.Handle
          (ok
            (ti.spawn
              (lambda () : i64
                (v64.set-ref! (&mut items) 0 5)
                (v64.len (& items))))))]
      (let
        [a (mk)]
        [b (mk)]
        (+ 40 (j a) (j b))))))