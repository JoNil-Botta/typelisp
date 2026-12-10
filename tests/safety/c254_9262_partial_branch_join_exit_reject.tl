;; #9262: handle joined on only one branch, then leaves inner scope, then destroy.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (go [flag : bool]) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (let
      [code : i64
        (match (ti.spawn
          (lambda () : i64
            (string-length text)))
          [(ti.I64SpawnErr _) 1]
          [(ti.I64SpawnOk w)
            (if flag
              (ti.join-value-or (ti.join w) -1)
              0)])]
      (arena.destroy-safe! owner)
      code)))

(define (main) : i64
  (go false))