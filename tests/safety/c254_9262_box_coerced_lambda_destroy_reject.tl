;; #9262: an arena cannot be destroyed after a Box-wrapped lambda
;; over it started a worker whose handle is dropped.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (run-box [b : (Box (-> ti.SpawnResult))]) : unit
  (let
    [f (deref b)]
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
      (run-box (box f))
      (arena.destroy-safe! owner)
      42)))