;; #9262 helper join control: in-unit helper unconditionally joining handle allows rewind + destroy.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (join-code [worker : ti.Handle]) : i64
  (match (ti.join worker)
    [(ti.I64JoinOk value) value]
    [(ti.I64JoinErr _) -1]))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [kept : String (in-arena owner (string.append "kept" "-value"))]
    [phase : arena.ArenaPhase (arena.phase owner)]
    [temp : String (in-arena owner (string.append "temp" "-value"))]
    [temp-len : i64 (string-length temp)]
    (match (ti.spawn
      (lambda () : i64
        (+ temp-len (string-length kept))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk worker)
        (let
          [joined : i64 (join-code worker)]
          (arena.rewind-safe! phase)
          (arena.destroy-safe! owner)
          (if (= joined 20)
            42
            2))])))