;; #9262 joined twin: with-bound atomic arena with a non-arena-ending cleanup
;; allows with-escape once the spawned thread handle is joined.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (noop-arena [a : (arena.Arena r)]) : unit
  unit)

(define (main) : i64
  (with
    ([owner (arena.make-atomic) noop-arena])
    (let
      [text (in-arena owner (string.append "owned" "-text"))]
      [n : i64
        (match (ti.spawn
          (lambda () : i64
            (string-length text)))
          [(ti.I64SpawnErr _) 0]
          [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)])]
      (with-escape owner (in-arena owner (+ n 32))))))