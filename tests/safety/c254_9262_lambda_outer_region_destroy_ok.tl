;; #9262 positive: an outer region tag `(in owner (-> ti.SpawnResult))` on a
;; function value returning a plain `SpawnResult` (zero spawned threads) must
;; not trigger E0212 on destroy.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)

(define (make-err) : (-> ti.SpawnResult)
  (lambda () : ti.SpawnResult
    (ti.I64SpawnErr "none")))

(define (run-and-join [f : (-> ti.SpawnResult)]) : i64
  (match (f)
    [(ti.I64SpawnErr _) 42]
    [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)]))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [f (in-arena owner (make-err))]
    [r : i64 (run-and-join f)]
    (arena.destroy-safe! owner)
    r))