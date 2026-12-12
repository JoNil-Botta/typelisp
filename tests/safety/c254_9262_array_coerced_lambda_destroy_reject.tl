;; #9262: an arena cannot be destroyed after an Array-wrapped lambda
;; over it started a worker whose handle is dropped.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (run-arr [a : (Array (-> ti.SpawnResult) 1)]) : unit
  (let
    [f (array-ref a 0)]
    [_ (f)]
    unit))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (let
      [f
        (lambda () : ti.SpawnResult
          (let
            [text (in-arena owner (string.append "owned" "-text"))]
            (ti.spawn
              (lambda () : i64
                (string-length text)))))]
      (run-arr (array f))
      (arena.destroy-safe! owner)
      42)))