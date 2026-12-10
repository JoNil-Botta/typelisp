;; #9262 positive twin: early-return spawned thread handle joined by the caller
;; allows `destroy-safe!`, and coercing a global-arena lambda to plain
;; `(-> ti.SpawnResult)` succeeds when `g-owner` is not destroyed.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(define (run-and-join [f : (-> ti.SpawnResult)]) : i64
  (match (f)
    [(ti.I64SpawnErr _) 0]
    [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)]))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    [spawn-early
      (lambda () : ti.SpawnResult
        (return
          (ti.spawn
            (lambda () : i64
              (string-length text)))))]
    [r1 : i64
      (match (spawn-early)
        [(ti.I64SpawnErr _) 0]
        [(ti.I64SpawnOk w) (ti.join-value-or (ti.join w) -1)])]
    [r2 : i64
      (run-and-join
        (lambda () : ti.SpawnResult
          (let
            [gtext (in-arena g-owner (string.append "owned" "-text"))]
            (ti.spawn
              (lambda () : i64
                (string-length gtext))))))]
    (arena.destroy-safe! owner)
    (+ (+ r1 r2) 22)))