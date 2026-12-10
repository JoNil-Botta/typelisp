;; #9262 positive twin: lambdas that join their spawned handle (including
;; nested lambdas) or return the handle for the caller to join allow
;; `destroy-safe!` cleanly.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [t1 : String (in-arena owner (string.append "owned" "-text"))]
    [t2 : String (in-arena owner (string.append "owned" "-text"))]
    [joined-nested
      (lambda () : i64
        (let
          [inner
            (lambda () : i64
              (match (ti.spawn
                (lambda () : i64
                  (string-length t1)))
                [(ti.I64SpawnErr _) 0]
                [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)]))]
          (inner)))]
    [spawn-and-return
      (lambda () : ti.SpawnResult
        (ti.spawn
          (lambda () : i64
            (string-length t2))))]
    [r1 : i64 (joined-nested)]
    [r2 : i64
      (match (spawn-and-return)
        [(ti.I64SpawnErr _) 0]
        [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)])]
    (arena.destroy-safe! owner)
    (+ (+ r1 r2) 22)))