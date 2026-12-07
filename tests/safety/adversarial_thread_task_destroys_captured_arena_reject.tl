;; A task may not destroy an arena it captured.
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

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    (j
      (ok
        (ti.spawn
          (lambda () : i64
            (arena.destroy-safe! owner)
            42))))))