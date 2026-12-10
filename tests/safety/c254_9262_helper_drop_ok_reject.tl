;; #9262 helper: handle moved into helper that drops it, then destroy.
(import stdlib.thread)
(import stdlib.io)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (io.panic "spawn failed")]))

(define (lose [h : ti.Handle]) : i64
  0)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    [w
      (ok
        (ti.spawn
          (lambda () : i64
            (string-length text))))]
    (lose w)
    (arena.destroy-safe! owner)
    42))