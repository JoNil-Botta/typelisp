;; #9262: an arena cannot be destroyed after a higher-order lambda
;; over it started a worker whose handle is dropped.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (run2 [f : (-> (-> ti.SpawnResult))]) : unit
  (let
    [g (f)]
    [_ (g)]
    unit))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    (run2
      (lambda () : (-> ti.SpawnResult)
        (lambda () : ti.SpawnResult
          (let
            [text (in-arena owner (string.append "owned" "-text"))]
            (ti.spawn
              (lambda () : i64
                (string-length text)))))))
    (arena.destroy-safe! owner)
    42))