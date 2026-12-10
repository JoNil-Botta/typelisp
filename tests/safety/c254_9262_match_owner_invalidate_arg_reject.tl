;; #9262: match-bound atomic arena passed to an :invalidate helper whose later
;; argument spawns a thread using the arena must still run release checks.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (release [owner : (arena.Arena r) (:invalidate r)] [extra : i64]) : i64
  (arena.destroy-safe! owner)
  extra)

(define (main) : i64
  (match (arena.make-atomic)
    [owner
      (let
        [text (in-arena owner (string.append "owned" "-text"))]
        [w (ti.I64SpawnErr "none")]
        (let
          [res : i64
            (release
              owner
              (match (ti.spawn
                (lambda () : i64
                  (string-length text)))
                [(ti.I64SpawnOk w2)
                  (set! w (ti.I64SpawnOk w2))
                  42]
                [(ti.I64SpawnErr _) 1]))]
          (match w
            [(ti.I64SpawnOk h)
              (ti.join-value-or (ti.join h) -1)
              res]
            [(ti.I64SpawnErr _) res])))]))