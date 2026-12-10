;; #9262: binding a Box-wrapped lambda to an explicit `(Box (-> ti.SpawnResult))`
;; annotation and passing it to `run-box` erases the return region tag and must
;; mark `g-owner` unjoined so `with-escape g-owner` rejects with E0212.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(define (run-box [b : (Box (-> ti.SpawnResult))]) : unit
  (let
    [f (deref b)]
    [_ (f)]
    unit))

(define (main) : i64
  (let
    [f
      (lambda () : ti.SpawnResult
        (let
          [text (in-arena g-owner (string.append "owned" "-text"))]
          (ti.spawn
            (lambda () : i64
              (string-length text)))))]
    [b : (Box (-> ti.SpawnResult)) (box f)]
    (run-box b)
    (with-escape g-owner (in-arena g-owner 42))))