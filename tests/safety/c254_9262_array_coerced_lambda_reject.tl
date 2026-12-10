;; #9262: passing an Array-wrapped lambda to `(Array (-> ti.SpawnResult) 1)`
;; erases the return region tag and must mark `g-owner` unjoined so
;; `with-escape g-owner` rejects with E0212.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(define (run-arr [a : (Array (-> ti.SpawnResult) 1)]) : unit
  (let
    [f (array-ref a 0)]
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
    (run-arr (array f))
    (with-escape g-owner (in-arena g-owner 42))))