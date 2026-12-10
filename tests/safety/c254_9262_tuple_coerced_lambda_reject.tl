;; #9262: passing a Tuple-wrapped lambda to `(Tuple i64 (-> ti.SpawnResult))`
;; erases the return region tag and must mark `g-owner` unjoined so
;; `with-escape g-owner` rejects with E0212.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(define (run-tup [t : (Tuple i64 (-> ti.SpawnResult))]) : unit
  (let
    [f (tuple-ref t 1)]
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
    (run-tup (tuple 1 f))
    (with-escape g-owner (in-arena g-owner 42))))