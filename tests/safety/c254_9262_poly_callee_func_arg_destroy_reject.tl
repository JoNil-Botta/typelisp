;; #9262: an arena cannot be destroyed after a lambda passed to a lifetime-polymorphic callee
;; over it started a worker whose handle is dropped.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (run-poly [_o : (& a (arena.Arena r))] [f : (-> (in r ti.SpawnResult))]) : unit
  (let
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
      (run-poly (& owner) f)
      (arena.destroy-safe! owner)
      42)))