;; #9262: coercing a higher-order lambda `(-> (-> (in g-owner ti.SpawnResult)))`
;; to `(-> (-> ti.SpawnResult))` erases the nested return region tag and must
;; mark `g-owner` unjoined so `with-escape g-owner` rejects with E0212.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(define (run2 [f : (-> (-> ti.SpawnResult))]) : unit
  (let
    [g (f)]
    [_ (g)]
    unit))

(define (main) : i64
  (run2
    (lambda () : (-> ti.SpawnResult)
      (lambda () : ti.SpawnResult
        (let
          [text (in-arena g-owner (string.append "owned" "-text"))]
          (ti.spawn
            (lambda () : i64
              (string-length text)))))))
  (with-escape g-owner (in-arena g-owner 42)))