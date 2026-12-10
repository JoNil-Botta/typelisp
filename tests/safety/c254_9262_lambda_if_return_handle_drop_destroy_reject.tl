;; #9262: lambda returning a spawned thread handle via an `if`-branch early
;; `(return ...)` with an untagged `SpawnErr` tail must preserve the outer
;; atomic arena region tag so dropping the returned handle rejects
;; `destroy-safe!`.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    [spawn-it
      (lambda ([flag : bool]) : ti.SpawnResult
        (if flag
          (return
            (ti.spawn
              (lambda () : i64
                (string-length text))))
          (ti.I64SpawnErr "err")))]
    (let
      [_ (spawn-it true)]
      unit)
    (arena.destroy-safe! owner)
    42))