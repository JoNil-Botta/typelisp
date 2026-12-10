;; #9262 agg: handle from ok stored in struct, then destroy before join.
(import stdlib.thread)
(import stdlib.io)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(defstruct Holder
  (w ti.Handle))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (io.panic "spawn failed")]))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    [b
      (Holder
        (ok
          (ti.spawn
            (lambda () : i64
              (string-length text)))))]
    (arena.destroy-safe! owner)
    (ti.join-value-or (ti.join b.w) 0)))