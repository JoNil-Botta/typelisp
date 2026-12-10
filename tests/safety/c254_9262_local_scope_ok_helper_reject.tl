;; #9262 local: handle unwrapped via helper leaves inner scope unjoined, then destroy.
(import stdlib.thread)
(import stdlib.io)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (io.panic "spawn failed")]))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (let
      [w
        (ok
          (ti.spawn
            (lambda () : i64
              (string-length text))))]
      0)
    (arena.destroy-safe! owner)
    42))