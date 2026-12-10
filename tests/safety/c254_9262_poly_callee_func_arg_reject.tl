;; #9262: passing a lambda returning `(in owner ti.SpawnResult)` to a
;; lifetime-polymorphic callee `(run-poly (& g-owner) f)` must not subtract the
;; instantiated `want` owner; inside `run-poly` `r` is abstract and `(f)` can
;; drop the handle, so `with-escape g-owner` must reject with E0212.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define g-owner
  (arena.make-atomic))

(define (run-poly [_o : (& a (arena.Arena r))] [f : (-> (in r ti.SpawnResult))]) : unit
  (let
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
    (run-poly (& g-owner) f)
    (with-escape g-owner (in-arena g-owner 42))))