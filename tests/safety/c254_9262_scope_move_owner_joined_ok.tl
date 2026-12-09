;; #9262 joined twin: scope-crossing move of atomic arena (`owner1 -> owner2`)
;; allows `destroy-safe! owner2` once spawned thread handles are joined.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [n : i64 0]
    [owner2
      (let
        [owner1 (arena.make-atomic)]
        [text (in-arena owner1 (string.append "owned" "-text"))]
        (set!
          n
          (match (ti.spawn
            (lambda () : i64
              (string-length text)))
            [(ti.I64SpawnErr _) 0]
            [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)]))
        owner1)]
    (arena.destroy-safe! owner2)
    (+ n 32)))
