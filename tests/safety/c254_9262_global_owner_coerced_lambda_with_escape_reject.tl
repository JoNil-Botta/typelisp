;; #9262: coercing a zero-capture global-arena lambda returning a thread handle
;; to a plain `(-> ti.SpawnResult)` erases the return region tag and must mark
;; `g-owner` unjoined so `with-escape g-owner` rejects with E0212.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(define (run-and-drop [f : (-> ti.SpawnResult)]) : unit
  (let
    [_ (f)]
    unit))

(define (main) : i64
  (run-and-drop
    (lambda () : ti.SpawnResult
      (let
        [text (in-arena g-owner (string.append "owned" "-text"))]
        (ti.spawn
          (lambda () : i64
            (string-length text))))))
  (with-escape g-owner (in-arena g-owner 42)))