;; #9262: binding a zero-capture global-arena lambda to an explicit
;; `(-> ti.SpawnResult)` annotation erases the return region tag and must mark
;; `g-owner` unjoined so `with-escape g-owner` rejects with E0212.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(define (main) : i64
  (let
    [f : (-> ti.SpawnResult)
      (lambda () : ti.SpawnResult
        (let
          [text (in-arena g-owner (string.append "owned" "-text"))]
          (ti.spawn
            (lambda () : i64
              (string-length text)))))]
    (let
      [_ (f)]
      unit)
    (with-escape g-owner (in-arena g-owner 42))))