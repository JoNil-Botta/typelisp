;; #9262: lambda returning a spawned thread handle via early `(return ...)`
;; must preserve the outer atomic arena region tag so dropping the returned
;; handle in the caller rejects `destroy-safe!`.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    [spawn-it
      (lambda () : ti.SpawnResult
        (return
          (ti.spawn
            (lambda () : i64
              (string-length text)))))]
    (let
      [_ (spawn-it)]
      unit)
    (arena.destroy-safe! owner)
    42))