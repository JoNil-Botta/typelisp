;; #9262: an arena cannot be destroyed after a coerced lambda argument
;; over it started a worker whose handle is dropped.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (run-and-drop [f : (-> ti.SpawnResult)]) : unit
  (let
    [_ (f)]
    unit))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (run-and-drop
      (lambda () : ti.SpawnResult
        (let
          [text (in-arena owner (string.append "owned" "-text"))]
          (ti.spawn
            (lambda () : i64
              (string-length text))))))
    (arena.destroy-safe! owner)
    42))