;; #9262: an arena cannot be destroyed after a lambda in a partially erased tuple
;; over it started a worker whose handle is dropped.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(defstruct PairWrap
  (:lifetimes r)
  (p (Tuple (-> (in r ti.SpawnResult)) (-> ti.SpawnResult))))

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
      [pw (PairWrap (tuple f f))]
      [g (tuple-ref pw.p 1)]
      [_ (g)]
      (arena.destroy-safe! owner)
      42)))