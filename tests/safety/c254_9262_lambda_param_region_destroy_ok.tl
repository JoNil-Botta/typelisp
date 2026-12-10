;; #9262 positive: a parameter region tag on a function value returning a plain
;; `SpawnResult` (zero spawned threads) must not trigger E0212 on destroy.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)

(define (run [f : (-> String ti.SpawnResult)]) : i64
  (match (f "none")
    [(ti.I64SpawnErr _) 42]
    [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)]))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [f
      (lambda ([s : (in owner String)]) : ti.SpawnResult
        (ti.I64SpawnErr "none"))]
    [r : i64 (run f)]
    (arena.destroy-safe! owner)
    r))