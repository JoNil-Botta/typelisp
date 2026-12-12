;; #9262: an arena cannot be destroyed after a coerced let-bound lambda
;; over it started a worker whose handle is dropped.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (let
      [f : (-> ti.SpawnResult)
        (lambda () : ti.SpawnResult
          (let
            [text (in-arena owner (string.append "owned" "-text"))]
            (ti.spawn
              (lambda () : i64
                (string-length text)))))]
      (let
        [_ (f)]
        unit)
      (arena.destroy-safe! owner)
      42)))